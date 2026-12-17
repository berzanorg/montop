//! The report computes rates from the samples kept here.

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
const counters = metrics.counters;
const Unit = service.Unit;

const sample_count_max = constants.sample_count_max;

/// This is one unit's readings in one tick, with `null` for an unknown value.
pub const UnitReading = struct {
    usage_usec: ?u64,
    memory_stat: ?service.MemoryStat,
    thread_count: ?u32,
    pin_count: ?u32,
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
    cpu_pressure_stall_us: ?u64,
    meminfo: ?memory.Meminfo,
    /// This points at storage filled once at startup.
    interface_name: ?[]const u8,
    /// This holds the counters of the interface that had the default route at startup.
    link_stats: ?network.LinkStats,
    udp_in_error_count: ?u64,
    disk_stat: ?triedb.DiskStat,
    /// This is `null` for a unit with a closed required file, as when it is not running.
    services: std.enums.EnumArray(Unit, ?UnitReading),

    comptime {
        assert(@sizeOf(Sample) == 4712);
    }
};

/// This holds the last `sample_count_max` samples, oldest first, in one column per source.
/// It also holds what outlives the window, like the newest sample and the increases.
/// Slices and pointers into it are valid until the next `push`.
pub const History = struct {
    sample_count: u32,
    cpu: [sample_count_max]?cpu.CpuSample,
    cpu_pressure: [sample_count_max]?cpu.PressureSample,
    network: [sample_count_max]network.NetworkSample,
    disk_stat: [sample_count_max]triedb.DiskStatSample,
    services: std.enums.EnumArray(Unit, [sample_count_max]service.ServiceSample),
    /// This is `null` for a tick without a good response.
    metrics: [sample_count_max]?Metrics,
    sample_newest: ?Sample,
    response_newest: ?metrics.Response,
    frequency_sums: cpu.FrequencySums,
    /// This is the time of the last good response, of any age.
    response_time_ms_previous: ?u64,
    /// This holds each counter's growth in this session, summed across resets.
    /// A counter whose sum overflowed is unknown for the rest of the session.
    metrics_increase: Metrics,
    /// This holds each metric's last known value, kept when a response lacks it.
    metrics_previous: Metrics,
    /// This is the last known block number, forgotten on a restart.
    block_number_previous: ?u64,
    /// This is the node's uptime when its block number last changed.
    block_change_uptime_us: ?u64,
    /// This is the last known reading of the default route's interface.
    link_stats_previous: ?network.LinkStats,
    /// This holds the interface's growth in this session, summed across resets.
    /// It is `null` for the rest of the session once a sum overflows.
    link_stats_increase: ?network.LinkStats,
    udp_in_error_count_previous: ?u64,
    udp_in_error_count_increase: ?u64,
    /// This never falls while the node runs.
    /// It is `null` before the first full window.
    /// It is 0 from a restart to the next full window.
    vote_count_missed: ?u64,
    /// This holds the missed votes' growth in this session, summed across restarts.
    /// It is `null` for the rest of the session once a sum overflows.
    vote_count_missed_increase: ?u64,

    comptime {
        assert(@sizeOf(History) == 12752);
    }

    pub const empty: History = .{
        .sample_count = 0,
        .cpu = undefined,
        .cpu_pressure = undefined,
        .network = undefined,
        .disk_stat = undefined,
        .services = .initUndefined(),
        .metrics = undefined,
        .sample_newest = null,
        .response_newest = null,
        .frequency_sums = .{ .time_ticks = 0, .khz_time_ticks = 0 },
        .response_time_ms_previous = null,
        .metrics_increase = .{ .values = .initFill(0), .present = counters },
        .metrics_previous = .empty,
        .block_number_previous = null,
        .block_change_uptime_us = null,
        .link_stats_previous = null,
        .link_stats_increase = std.mem.zeroes(network.LinkStats),
        .udp_in_error_count_previous = null,
        .udp_in_error_count_increase = 0,
        .vote_count_missed = null,
        .vote_count_missed_increase = 0,
    };

    pub fn cpuSamples(history: *const History) []const ?cpu.CpuSample {
        return history.cpu[0..history.sample_count];
    }

    pub fn cpuPressureSamples(history: *const History) []const ?cpu.PressureSample {
        return history.cpu_pressure[0..history.sample_count];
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
    pub fn findMetricsWindowStart(history: *const History) ?*const Metrics {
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

        if (history.sample_count == sample_count_max) {
            history.shift();
        } else {
            history.sample_count += 1;
        }
        const index = history.sample_count - 1;
        history.pushCpu(sample, index);
        history.cpu_pressure[index] = if (sample.cpu_pressure_stall_us) |stall_us|
            .{ .time_ms = sample.time_ms, .stall_us = stall_us }
        else
            null;
        history.pushNetwork(sample, index);
        history.pushUdpInErrorCount(sample);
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
        shiftColumn(?cpu.PressureSample, &history.cpu_pressure);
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
        if (history.link_stats_increase == null) assert(history.link_stats_previous != null);
        history.network[index] = .{ .time_ms = sample.time_ms, .link_stats = sample.link_stats };

        const link_stats = sample.link_stats orelse return;
        // The first reading gives an increase of 0.
        const link_stats_previous = history.link_stats_previous orelse link_stats;
        history.link_stats_previous = link_stats;
        const increase = history.link_stats_increase orelse return;
        history.link_stats_increase = calculateLinkStatsIncrease(.{
            .increase = increase,
            .earlier = link_stats_previous,
            .later = link_stats,
        });
    }

    fn pushUdpInErrorCount(history: *History, sample: *const Sample) void {
        if (history.udp_in_error_count_increase == null) {
            assert(history.udp_in_error_count_previous != null);
        }
        const udp_in_error_count = sample.udp_in_error_count orelse return;
        const udp_in_error_count_previous =
            history.udp_in_error_count_previous orelse udp_in_error_count;
        history.udp_in_error_count_previous = udp_in_error_count;
        const increase = history.udp_in_error_count_increase orelse return;
        assert(increase <= udp_in_error_count_previous);
        history.udp_in_error_count_increase = if (udp_in_error_count < udp_in_error_count_previous)
            null
        else
            increase + (udp_in_error_count - udp_in_error_count_previous);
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

        if (history.response_time_ms_previous) |time_ms_previous| {
            const is_restart = isRestart(.{
                .time_ms_previous = time_ms_previous,
                .time_ms = options.time_ms,
                // The last known uptime is the previous response's.
                .uptime_us_previous = history.metrics_previous.get(.monad_total_uptime_us).?,
                .uptime_us = uptime_us,
            });
            if (is_restart) history.forgetNode(options.index);
        }
        if (now.get(.monad_execution_ledger_block_num)) |block_number| {
            const block_number_previous = history.block_number_previous orelse block_number;
            if (block_number != block_number_previous) history.block_change_uptime_us = uptime_us;
            history.block_number_previous = block_number;
        }
        history.pushIncrease(now);
        history.pushVoteCountMissed();
        history.response_time_ms_previous = options.time_ms;
    }

    /// This forgets what came from the node before it restarted, except the increases.
    /// Every counter of the new node started at 0.
    fn forgetNode(history: *History, index: u32) void {
        @memset(history.metrics[0..index], null);
        history.metrics_previous = .zeroes;
        history.block_number_previous = null;
        history.block_change_uptime_us = null;
        history.vote_count_missed = 0;
    }

    /// This adds each counter's growth to its increase and keeps each metric's last known value.
    fn pushIncrease(history: *History, now: *const Metrics) void {
        assert(history.metrics_increase.present.subsetOf(counters));
        const counters_overflowed = counters.differenceWith(history.metrics_increase.present);
        assert(counters_overflowed.subsetOf(history.metrics_previous.present));
        for (std.enums.values(Metric)) |metric| {
            const value = now.get(metric) orelse continue;
            // A counter's first value gives an increase of 0.
            const value_previous = history.metrics_previous.get(metric) orelse value;
            history.metrics_previous.set(metric, value);
            const increase = history.metrics_increase.get(metric) orelse continue;
            // A count lower than its last known value was reset to 0.
            const growth = if (value < value_previous) value else value - value_previous;
            const sum = std.math.add(u64, increase, growth) catch {
                history.metrics_increase.present.remove(metric);
                continue;
            };
            history.metrics_increase.set(metric, sum);
        }
    }

    /// This raises the missed votes to their smallest value in a full window of responses.
    fn pushVoteCountMissed(history: *History) void {
        // In a shorter window every response can be from before a vote.
        if (history.sample_count < sample_count_max) return;
        var vote_count_missed_min: u64 = std.math.maxInt(u64);
        for (&history.metrics) |*slot| {
            const slot_metrics = if (slot.*) |*slot_metrics| slot_metrics else return;
            const slot_vote_count_missed =
                slot_metrics.calculateVoteCountMissed() orelse return;
            vote_count_missed_min = @min(vote_count_missed_min, slot_vote_count_missed);
        }
        // The first value gives an increase of 0.
        const vote_count_missed_previous = history.vote_count_missed orelse vote_count_missed_min;
        const vote_count_missed = @max(vote_count_missed_previous, vote_count_missed_min);
        history.vote_count_missed = vote_count_missed;
        const increase = history.vote_count_missed_increase orelse return;
        const growth = vote_count_missed - vote_count_missed_previous;
        history.vote_count_missed_increase = std.math.add(u64, increase, growth) catch null;
    }
};

fn shiftColumn(comptime T: type, column: *[sample_count_max]T) void {
    @memmove(column[0 .. sample_count_max - 1], column[1..]);
}

/// This adds each counter's growth to the increase, `null` when a sum overflows.
fn calculateLinkStatsIncrease(options: struct {
    increase: network.LinkStats,
    earlier: network.LinkStats,
    later: network.LinkStats,
}) ?network.LinkStats {
    // A drop means the counters were reset to 0.
    const is_reset = isDrop(.{ .earlier = options.earlier, .later = options.later });
    var increase = options.increase;
    inline for (comptime std.meta.fieldNames(network.LinkStats)) |name| {
        const earlier = @field(options.earlier, name);
        const later = @field(options.later, name);
        const growth = if (is_reset) later else later - earlier;
        const counter_increase = &@field(increase, name);
        counter_increase.* = std.math.add(u64, counter_increase.*, growth) catch return null;
    }
    return increase;
}

/// This is true when any counter went down.
fn isDrop(options: struct { earlier: network.LinkStats, later: network.LinkStats }) bool {
    inline for (comptime std.meta.fieldNames(network.LinkStats)) |name| {
        if (@field(options.later, name) < @field(options.earlier, name)) return true;
    }
    return false;
}

/// This is true when the uptime went down, or grew too little for the time passed.
fn isRestart(options: struct {
    time_ms_previous: u64,
    time_ms: u64,
    uptime_us_previous: u64,
    uptime_us: u64,
}) bool {
    assert(options.time_ms_previous <= options.time_ms);
    if (options.uptime_us < options.uptime_us_previous) return true;
    const uptime_ms_growth = (options.uptime_us - options.uptime_us_previous) / std.time.us_per_ms;
    const elapsed_ms = options.time_ms - options.time_ms_previous;
    return elapsed_ms -| uptime_ms_growth > constants.uptime_lag_ms_max;
}

const placeholders_none: [cpu.cpu_count_max]?cpu.FrequencyPlaceholders = @splat(null);

/// This builds a test sample at `time_ms` with no source.
pub fn buildSample(time_ms: u64) Sample {
    return .{
        .time_ms = time_ms,
        .cpu_model = null,
        .frequency_placeholders = &placeholders_none,
        .proc_stat = null,
        .thread_count = null,
        .cpu_frequencies_khz = @splat(null),
        .cpu_temperature_millicelsius = null,
        .cpu_pressure_stall_us = null,
        .meminfo = null,
        .interface_name = null,
        .link_stats = null,
        .udp_in_error_count = null,
        .disk_stat = null,
        .services = .initFill(null),
    };
}

/// This is a `/proc/stat` with one CPU, which is busy for `time_ticks_busy`.
fn buildProcStat(time_ticks_busy: u64) cpu.ProcStat {
    var cpu_time_ticks_busy: [cpu.cpu_count_max]?u64 = @splat(null);
    cpu_time_ticks_busy[0] = time_ticks_busy;
    return .{
        .time_ticks_busy = time_ticks_busy,
        .time_ticks_total = 2 * time_ticks_busy,
        .cpu_count = 1,
        .cpu_time_ticks_busy = cpu_time_ticks_busy,
    };
}

fn buildLinkStats(value: u64) network.LinkStats {
    return .{
        .rx_bytes = value,
        .tx_bytes = value,
        .rx_errors = value,
        .tx_errors = value,
        .rx_dropped = value,
        .tx_dropped = value,
    };
}

fn buildResponseAt(uptime_ms: u64) metrics.Response {
    return metrics.buildResponse(&.{
        .{ .metric = .monad_total_uptime_us, .value = uptime_ms * std.time.us_per_ms },
    });
}

/// This builds a history that read `values` of `metric` one tick apart, with no restart.
fn buildHistoryOfMetric(metric: Metric, values: []const ?u64) History {
    var history: History = .empty;
    for (values, 0..) |value, tick| {
        const response = metrics.buildResponse(&.{
            .{ .metric = .monad_total_uptime_us, .value = (10_000 + tick * 250) * 1000 },
            .{ .metric = metric, .value = value },
        });
        history.push(&buildSample(tick * 250), .{ .response = &response });
    }
    return history;
}

test "History.findMetricsWindowStart" {
    var history: History = .empty;
    try std.testing.expectEqual(null, history.findMetricsWindowStart());
    history.push(&buildSample(0), .{ .response = null });
    try std.testing.expectEqual(null, history.findMetricsWindowStart());
    for (1..3) |tick| {
        const response = buildResponseAt(10_000 + tick * 250);
        history.push(&buildSample(tick * 250), .{ .response = &response });
    }
    const uptime_us = history.findMetricsWindowStart().?.get(.monad_total_uptime_us);
    try std.testing.expectEqual(10_250_000, uptime_us);
}

test "History.push" {
    var placeholders = placeholders_none;
    placeholders[0] = .{ .scaling_min_freq = 600_000, .cpuinfo_min_freq = 400_000 };
    var history: History = .empty;

    var sample = buildSample(0);
    sample.frequency_placeholders = &placeholders;
    sample.proc_stat = buildProcStat(100);
    sample.link_stats = buildLinkStats(1000);
    sample.udp_in_error_count = 40;
    sample.disk_stat = .{
        .read_ios = 1,
        .read_ticks = 2,
        .write_sectors = 4,
    };
    sample.services.set(.monad_bft, .{
        .usage_usec = 7000,
        .memory_stat = null,
        .thread_count = 29,
        .pin_count = null,
    });
    const response_first = metrics.buildResponse(&.{
        .{ .metric = .monad_total_uptime_us, .value = 10_000_000 },
        .{ .metric = .monad_execution_ledger_block_num, .value = 5 },
        .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 7 },
    });
    history.push(&sample, .{ .response = &response_first });

    sample.time_ms = 250;
    sample.proc_stat = buildProcStat(110);
    sample.cpu_pressure_stall_us = 310;
    sample.cpu_frequencies_khz[0] = 4_000_000;
    sample.link_stats = buildLinkStats(2000);
    sample.udp_in_error_count = 43;
    const response = metrics.buildResponse(&.{
        .{ .metric = .monad_total_uptime_us, .value = 10_250_000 },
        .{ .metric = .monad_execution_ledger_block_num, .value = 6 },
        .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 9 },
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
    try std.testing.expectEqualSlices(?cpu.PressureSample, &.{
        null,
        .{ .time_ms = 250, .stall_us = 310 },
    }, history.cpuPressureSamples());
    try std.testing.expectEqualSlices(network.NetworkSample, &.{
        .{ .time_ms = 0, .link_stats = buildLinkStats(1000) },
        .{ .time_ms = 250, .link_stats = buildLinkStats(2000) },
    }, history.networkSamples());
    try std.testing.expectEqual(buildLinkStats(1000), history.link_stats_increase);
    try std.testing.expectEqual(43, history.udp_in_error_count_previous);
    try std.testing.expectEqual(43 - 40, history.udp_in_error_count_increase);
    try std.testing.expectEqual(2, history.diskStatSamples().len);
    try std.testing.expectEqual(sample.disk_stat, history.diskStatSamples()[1].disk_stat);
    try std.testing.expectEqualSlices(service.ServiceSample, &.{
        .{ .time_ms = 0, .usage_usec = 7000 },
        .{ .time_ms = 250, .usage_usec = 7000 },
    }, history.serviceSamples(.monad_bft));
    try std.testing.expectEqual(null, history.serviceSamples(.monad_rpc)[1].usage_usec);
    try std.testing.expectEqual(response_first.metrics, history.findMetricsWindowStart().?.*);
    try std.testing.expectEqual(response, history.response_newest.?);
    try std.testing.expectEqual(10_250_000, history.block_change_uptime_us);
    const timeout_increase =
        history.metrics_increase.get(.monad_state_consensus_events_enter_new_round_tc);
    try std.testing.expectEqual(9 - 7, timeout_increase);
    try std.testing.expectEqual(250, history.sample_newest.?.time_ms);
}

test "History.push when the history is full" {
    comptime assert(sample_count_max == 11);
    var history: History = .empty;
    for (0..30) |tick| {
        var sample = buildSample(tick * 250);
        sample.proc_stat = buildProcStat(tick);
        sample.cpu_pressure_stall_us = tick;
        sample.link_stats = buildLinkStats(tick);
        const response = buildResponseAt(10_000 + tick * 250);
        // The last tick has no response, so its slot must not keep the copy that the shift left.
        history.push(&sample, .{ .response = if (tick == 29) null else &response });
    }
    try std.testing.expectEqual(11, history.sample_count);
    try std.testing.expectEqual(null, history.metrics[10]);
    for (
        history.cpuSamples(),
        history.cpuPressureSamples(),
        history.networkSamples(),
        history.diskStatSamples(),
        19..,
    ) |cpu_sample, pressure_sample, network_sample, disk_stat_sample, tick| {
        try std.testing.expectEqual(tick, cpu_sample.?.time_ticks_busy);
        const pressure_sample_expected: cpu.PressureSample = .{
            .time_ms = tick * 250,
            .stall_us = tick,
        };
        try std.testing.expectEqual(pressure_sample_expected, pressure_sample);
        try std.testing.expectEqual(tick * 250, network_sample.time_ms);
        try std.testing.expectEqual(buildLinkStats(tick), network_sample.link_stats);
        try std.testing.expectEqual(tick * 250, disk_stat_sample.time_ms);
    }
    try std.testing.expectEqual(19 * 250, history.serviceSamples(.monad_txgen)[0].time_ms);
    const uptime_us = history.findMetricsWindowStart().?.get(.monad_total_uptime_us);
    try std.testing.expectEqual((10_000 + 19 * 250) * 1000, uptime_us);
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
            .write_sectors = 0,
        };
        var sample = buildSample(time_ms);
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
        var sample = buildSample(tick * 250);
        sample.frequency_placeholders = &placeholders;
        sample.proc_stat = if (time_ticks_busy) |busy| buildProcStat(busy) else null;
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

test "History.push when a link counter goes down" {
    inline for (comptime std.meta.fieldNames(network.LinkStats)) |name| {
        for ([_]u64{ 1999, 2000 }) |value| {
            var history: History = .empty;
            var sample = buildSample(0);
            for ([_]u64{ 1000, 2000 }, 0..) |link_value, tick| {
                sample.time_ms = tick * 250;
                sample.link_stats = buildLinkStats(link_value);
                history.push(&sample, .{ .response = null });
            }
            sample.time_ms = 500;
            @field(sample.link_stats.?, name) = value;
            history.push(&sample, .{ .response = null });
            // A drop in one counter means all of them were reset to 0.
            var increase = buildLinkStats(1000);
            if (value < 2000) {
                increase = buildLinkStats(1000 + 2000);
                @field(increase, name) = 1000 + 1999;
            }
            try std.testing.expectEqual(increase, history.link_stats_increase);
        }
    }
}

test "History.push when a link reading is missing" {
    // The drop is seen across the gap, because the previous reading outlives it.
    var history: History = .empty;
    for ([_]?network.LinkStats{
        buildLinkStats(100),
        null,
        buildLinkStats(50),
    }, 0..) |link_stats, tick| {
        var sample = buildSample(tick * 250);
        sample.link_stats = link_stats;
        history.push(&sample, .{ .response = null });
    }
    try std.testing.expectEqual(buildLinkStats(50), history.link_stats_increase);
}

test "History.push when a link reading first appears" {
    var history: History = .empty;
    for ([_]?network.LinkStats{ null, buildLinkStats(70) }, 0..) |link_stats, tick| {
        var sample = buildSample(tick * 250);
        sample.link_stats = link_stats;
        history.push(&sample, .{ .response = null });
    }
    try std.testing.expectEqual(buildLinkStats(0), history.link_stats_increase);
}

test "History.push when a link increase overflows" {
    const count_max = std.math.maxInt(u64);
    const cases = [_]struct { values: []const u64, increase: ?u64 }{
        .{ .values = &.{ 1, count_max, 1 }, .increase = (count_max - 1) + 1 },
        .{ .values = &.{ 0, count_max, 1 }, .increase = null },
        .{ .values = &.{ 0, count_max, 1, 2 }, .increase = null },
    };
    inline for (comptime std.meta.fieldNames(network.LinkStats)) |name| {
        for (cases) |case| {
            var history: History = .empty;
            for (case.values, 0..) |value, tick| {
                var sample = buildSample(tick * 250);
                sample.link_stats = buildLinkStats(0);
                @field(sample.link_stats.?, name) = value;
                history.push(&sample, .{ .response = null });
            }
            const increase = if (history.link_stats_increase) |link_stats_increase|
                @field(link_stats_increase, name)
            else
                null;
            try std.testing.expectEqual(case.increase, increase);
        }
    }
}

fn pushUdpInErrorCounts(history: *History, udp_in_error_counts: []const ?u64) void {
    for (udp_in_error_counts, 0..) |udp_in_error_count, tick| {
        var sample = buildSample(tick * 250);
        sample.udp_in_error_count = udp_in_error_count;
        history.push(&sample, .{ .response = null });
    }
}

test "History.push when a UDP reading is missing" {
    var history: History = .empty;
    pushUdpInErrorCounts(&history, &.{ 100, null, 130 });

    try std.testing.expectEqual(130 - 100, history.udp_in_error_count_increase);
}

test "History.push when a UDP reading first appears" {
    var history: History = .empty;
    pushUdpInErrorCounts(&history, &.{ null, 70 });

    try std.testing.expectEqual(0, history.udp_in_error_count_increase);
}

test "History.push when a UDP increase is the largest" {
    const count_max = std.math.maxInt(u64);
    var history: History = .empty;
    pushUdpInErrorCounts(&history, &.{ 0, count_max - 1, count_max });

    try std.testing.expectEqual(count_max, history.udp_in_error_count_increase);
}

test "History.push when a metric count goes down" {
    const metric: Metric = .monad_state_consensus_events_enter_new_round_tc;
    const cases = [_]struct { values: []const ?u64, increase: u64 }{
        .{ .values = &.{ 50, 49 }, .increase = 49 },
        .{ .values = &.{ 50, 50 }, .increase = 0 },
        .{ .values = &.{ 50, 100, 60 }, .increase = 50 + 60 },
        .{ .values = &.{ 50, null, 40 }, .increase = 40 },
        .{ .values = &.{ 50, null, 60 }, .increase = 10 },
        // The last known value of 100 outlives the gap, so 60 counts as a reset.
        .{ .values = &.{ 50, 100, null, 60 }, .increase = 50 + 60 },
    };
    for (cases) |case| {
        const history = buildHistoryOfMetric(metric, case.values);
        try std.testing.expectEqual(case.increase, history.metrics_increase.get(metric));
    }
}

test "History.push when a metric first appears" {
    const metric: Metric = .monad_state_consensus_events_enter_new_round_tc;
    for ([_][]const ?u64{ &.{70}, &.{ null, 70 } }) |values| {
        const history = buildHistoryOfMetric(metric, values);
        try std.testing.expectEqual(0, history.metrics_increase.get(metric));
    }
}

test "History.push when a metric is not a counter" {
    const cases = [_]struct { metric: Metric, increase: ?u64 }{
        .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .increase = 9 - 5 },
        .{ .metric = .monad_peer_disc_num_peers, .increase = null },
    };
    for (cases) |case| {
        const history = buildHistoryOfMetric(case.metric, &.{ 5, 9 });
        try std.testing.expectEqual(case.increase, history.metrics_increase.get(case.metric));
    }
}

test "History.push when a metric increase overflows" {
    const metric: Metric = .monad_state_consensus_events_enter_new_round_tc;
    // The largest value stands in for about 18 000 resets of values below 10^15.
    const count_max = std.math.maxInt(u64);
    const cases = [_]struct { values: []const ?u64, increase: ?u64 }{
        .{ .values = &.{ 1, count_max, 1 }, .increase = (count_max - 1) + 1 },
        .{ .values = &.{ 0, count_max, 1 }, .increase = null },
        .{ .values = &.{ 0, count_max, 1, 2 }, .increase = null },
    };
    for (cases) |case| {
        const history = buildHistoryOfMetric(metric, case.values);
        try std.testing.expectEqual(case.increase, history.metrics_increase.get(metric));
    }
}

test "History.push when the node restarts" {
    // Each row gives the third response's uptime and its time after the second.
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
        for (
            [_]u64{ 10_000, 10_250 },
            [_]u64{ 5, 6 },
            [_]u64{ 7, 12 },
            [_]u64{ 100, 105 },
            0..,
        ) |uptime_ms, block_number, timeout_count, udp_in_error_count, tick| {
            const response = metrics.buildResponse(&.{
                .{ .metric = .monad_total_uptime_us, .value = uptime_ms * 1000 },
                .{ .metric = .monad_execution_ledger_block_num, .value = block_number },
                .{
                    .metric = .monad_state_consensus_events_enter_new_round_tc,
                    .value = timeout_count,
                },
            });
            var sample = buildSample(tick * 250);
            sample.udp_in_error_count = udp_in_error_count;
            history.push(&sample, .{ .response = &response });
        }
        const response = metrics.buildResponse(&.{
            .{ .metric = .monad_total_uptime_us, .value = case.uptime_ms * 1000 },
            .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 15 },
        });
        var sample = buildSample(250 + case.elapsed_ms);
        sample.udp_in_error_count = 112;
        history.push(&sample, .{ .response = &response });
        // The first block number after a restart is not a block change.
        const response_next = metrics.buildResponse(&.{
            .{ .metric = .monad_total_uptime_us, .value = (case.uptime_ms + 250) * 1000 },
            .{ .metric = .monad_execution_ledger_block_num, .value = 7 },
            .{ .metric = .monad_dataplane_udp_total_send_errors, .value = 4 },
        });
        sample = buildSample(500 + case.elapsed_ms);
        sample.udp_in_error_count = 119;
        history.push(&sample, .{ .response = &response_next });

        try std.testing.expectEqual(119, history.udp_in_error_count_previous);
        try std.testing.expectEqual(119 - 100, history.udp_in_error_count_increase);
        const window_start = history.findMetricsWindowStart().?;
        const increase = &history.metrics_increase;
        const timeout_increase = increase.get(.monad_state_consensus_events_enter_new_round_tc);
        const send_error_increase = increase.get(.monad_dataplane_udp_total_send_errors);
        if (case.is_restart) {
            try std.testing.expectEqual(response.metrics, window_start.*);
            try std.testing.expectEqual(5 + 15, timeout_increase);
            // A metric first read after a restart counts from 0.
            try std.testing.expectEqual(4, send_error_increase);
            try std.testing.expectEqual(null, history.block_change_uptime_us);
        } else {
            try std.testing.expectEqual(10_000_000, window_start.get(.monad_total_uptime_us));
            try std.testing.expectEqual(5 + 3, timeout_increase);
            try std.testing.expectEqual(0, send_error_increase);
            const block_change_uptime_us = (case.uptime_ms + 250) * 1000;
            try std.testing.expectEqual(block_change_uptime_us, history.block_change_uptime_us);
        }
    }
}

test "History.push when the node restarts after an increase overflows" {
    const metric: Metric = .monad_state_consensus_events_enter_new_round_tc;
    var history = buildHistoryOfMetric(metric, &.{ 0, std.math.maxInt(u64), 1 });
    try std.testing.expectEqual(null, history.metrics_increase.get(metric));

    // The uptime goes down, so the node restarted.
    const response = metrics.buildResponse(&.{
        .{ .metric = .monad_total_uptime_us, .value = 1_000_000 },
        .{ .metric = metric, .value = 5 },
    });
    history.push(&buildSample(750), .{ .response = &response });
    try std.testing.expectEqual(response.metrics, history.findMetricsWindowStart().?.*);
    try std.testing.expectEqual(null, history.metrics_increase.get(metric));
}

test "History.push when the block number changes" {
    const block_number: Metric = .monad_execution_ledger_block_num;
    const cases = [_]struct { block_numbers: []const ?u64, block_change_uptime_us: ?u64 }{
        .{ .block_numbers = &.{ 5, 6 }, .block_change_uptime_us = 10_250_000 },
        .{ .block_numbers = &.{ 5, 5 }, .block_change_uptime_us = null },
        .{ .block_numbers = &.{ 5, null }, .block_change_uptime_us = null },
        .{ .block_numbers = &.{ null, 6 }, .block_change_uptime_us = null },
        .{ .block_numbers = &.{ 5, 6, 6 }, .block_change_uptime_us = 10_250_000 },
        .{ .block_numbers = &.{ 5, null, 5 }, .block_change_uptime_us = null },
        .{ .block_numbers = &.{ 5, null, 6 }, .block_change_uptime_us = 10_500_000 },
    };
    for (cases) |case| {
        var history: History = .empty;
        for (case.block_numbers, 0..) |value, tick| {
            const response = metrics.buildResponse(&.{
                .{ .metric = .monad_total_uptime_us, .value = (10_000 + tick * 250) * 1000 },
                .{ .metric = block_number, .value = value },
            });
            history.push(&buildSample(tick * 250), .{ .response = &response });
        }
        try std.testing.expectEqual(case.block_change_uptime_us, history.block_change_uptime_us);
    }
}

test "History.push when the response is missing" {
    var history: History = .empty;
    const block_number: Metric = .monad_execution_ledger_block_num;
    for ([_]?u64{ 5, null, 6 }, 0..) |value, tick| {
        const response = metrics.buildResponse(&.{
            .{ .metric = .monad_total_uptime_us, .value = (10_000 + tick * 250) * 1000 },
            .{ .metric = block_number, .value = value },
        });
        // The second tick has no response at all.
        history.push(&buildSample(tick * 250), .{
            .response = if (value == null) null else &response,
        });
        if (value == null) {
            try std.testing.expectEqual(null, history.response_newest);
            try std.testing.expectEqual(null, history.metrics[1]);
        }
    }
    // A missing response keeps the last known block number.
    try std.testing.expectEqual(10_500_000, history.block_change_uptime_us);
    const uptime_us = history.findMetricsWindowStart().?.get(.monad_total_uptime_us);
    try std.testing.expectEqual(10_000_000, uptime_us);
}

fn buildVoteCountMissedRepeated(
    comptime response_count: u32,
    vote_count_missed: ?u64,
) [response_count]?u64 {
    return @splat(vote_count_missed);
}

/// This pushes responses one tick apart, with no response for `null`.
/// Each run is a new start of the node, whose counters rise from 0.
fn pushVoteCountMissedRuns(history: *History, runs: []const []const ?u64) void {
    for (runs) |run| {
        var qc_count: u64 = 0;
        var vote_count_missed_previous: u64 = 0;
        for (run, 0..) |vote_count_missed_or_null, index| {
            const time_ms = if (history.sample_newest) |*sample| sample.time_ms + 250 else 0;
            const vote_count_missed = vote_count_missed_or_null orelse {
                history.push(&buildSample(time_ms), .{ .response = null });
                continue;
            };
            const uptime_us = (1_000 + index * 250) * 1000;
            const uptime_us_previous = history.metrics_previous.get(.monad_total_uptime_us);
            // The first response of a run lowers the uptime, so the node restarted.
            if (qc_count == 0 and uptime_us_previous != null) {
                assert(uptime_us < uptime_us_previous.?);
            }
            // A missed vote is a round entered without a vote.
            qc_count += 1 + (vote_count_missed -| vote_count_missed_previous);
            vote_count_missed_previous = vote_count_missed;
            const response = metrics.buildResponse(&.{
                .{ .metric = .monad_total_uptime_us, .value = uptime_us },
                .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = qc_count },
                .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 0 },
                .{
                    .metric = .monad_state_consensus_events_created_vote,
                    .value = qc_count + 1 - vote_count_missed,
                },
            });
            history.push(&buildSample(time_ms), .{ .response = &response });
        }
    }
}

const VoteCountMissedCase = struct {
    runs: []const []const ?u64,
    vote_count_missed: ?u64,
    increase: ?u64,
};

fn expectVoteCountMissed(cases: []const VoteCountMissedCase) !void {
    comptime assert(sample_count_max == 11);
    for (cases) |case| {
        var history: History = .empty;
        pushVoteCountMissedRuns(&history, case.runs);
        try std.testing.expectEqual(case.vote_count_missed, history.vote_count_missed);
        try std.testing.expectEqual(case.increase, history.vote_count_missed_increase);
    }
}

test "History.push when the window of missed votes is not full" {
    const cases = [_]VoteCountMissedCase{
        .{
            .runs = &.{&buildVoteCountMissedRepeated(10, 1)},
            .vote_count_missed = null,
            .increase = 0,
        },
        .{
            .runs = &.{&buildVoteCountMissedRepeated(11, 1)},
            .vote_count_missed = 1,
            .increase = 0,
        },
    };
    try expectVoteCountMissed(&cases);
}

test "History.push when a vote comes late" {
    const cases = [_]VoteCountMissedCase{.{
        .runs = &.{&.{ 0, 1, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1 }},
        .vote_count_missed = 0,
        .increase = 0,
    }};
    try expectVoteCountMissed(&cases);
}

test "History.push when a vote is missed" {
    const cases = [_]VoteCountMissedCase{
        .{
            .runs = &.{&(buildVoteCountMissedRepeated(5, 0) ++
                buildVoteCountMissedRepeated(10, 1))},
            .vote_count_missed = 0,
            .increase = 0,
        },
        .{
            .runs = &.{&(buildVoteCountMissedRepeated(5, 0) ++
                buildVoteCountMissedRepeated(11, 1))},
            .vote_count_missed = 1,
            .increase = 1,
        },
    };
    try expectVoteCountMissed(&cases);
}

test "History.push when the missed votes fall" {
    const cases = [_]VoteCountMissedCase{
        .{
            .runs = &.{&(buildVoteCountMissedRepeated(11, 1) ++
                buildVoteCountMissedRepeated(11, 0))},
            .vote_count_missed = 1,
            .increase = 0,
        },
        .{
            .runs = &.{&(buildVoteCountMissedRepeated(11, 1) ++
                buildVoteCountMissedRepeated(11, 0) ++
                buildVoteCountMissedRepeated(11, 2))},
            .vote_count_missed = 2,
            .increase = 1,
        },
    };
    try expectVoteCountMissed(&cases);
}

test "History.push when the window of missed votes has a missing response" {
    const cases = [_]VoteCountMissedCase{
        .{
            .runs = &.{&(buildVoteCountMissedRepeated(1, null) ++
                buildVoteCountMissedRepeated(10, 1))},
            .vote_count_missed = null,
            .increase = 0,
        },
        .{
            .runs = &.{&(buildVoteCountMissedRepeated(1, null) ++
                buildVoteCountMissedRepeated(11, 1))},
            .vote_count_missed = 1,
            .increase = 0,
        },
        .{
            .runs = &.{&(buildVoteCountMissedRepeated(11, 1) ++
                buildVoteCountMissedRepeated(1, null) ++
                buildVoteCountMissedRepeated(10, 2))},
            .vote_count_missed = 1,
            .increase = 0,
        },
        .{
            .runs = &.{&(buildVoteCountMissedRepeated(11, 1) ++
                buildVoteCountMissedRepeated(1, null) ++
                buildVoteCountMissedRepeated(11, 2))},
            .vote_count_missed = 2,
            .increase = 1,
        },
    };
    try expectVoteCountMissed(&cases);
}

test "History.push when the vote counters are missing" {
    var history: History = .empty;
    for (0..sample_count_max) |tick| {
        const response = buildResponseAt(10_000 + tick * 250);
        history.push(&buildSample(tick * 250), .{ .response = &response });
    }
    try std.testing.expectEqual(null, history.vote_count_missed);
    try std.testing.expectEqual(0, history.vote_count_missed_increase);
}

test "History.push when the vote counters are missing from an older response" {
    comptime assert(sample_count_max == 11);
    var history: History = .empty;
    for (0..23) |tick| {
        const vote_count_missed: u64 = if (tick < 11) 1 else 2;
        const qc_count = 100 + tick;
        const response = if (tick == 11)
            buildResponseAt(10_000 + tick * 250)
        else
            metrics.buildResponse(&.{
                .{ .metric = .monad_total_uptime_us, .value = (10_000 + tick * 250) * 1000 },
                .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = qc_count },
                .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 0 },
                .{
                    .metric = .monad_state_consensus_events_created_vote,
                    .value = qc_count + 1 - vote_count_missed,
                },
            });
        history.push(&buildSample(tick * 250), .{ .response = &response });
        // The response without counters stays in the window through tick 21.
        if (tick == 21) {
            try std.testing.expectEqual(1, history.vote_count_missed);
            try std.testing.expectEqual(0, history.vote_count_missed_increase);
        }
    }
    try std.testing.expectEqual(2, history.vote_count_missed);
    try std.testing.expectEqual(1, history.vote_count_missed_increase);
}

test "History.push when the node restarts after a missed vote" {
    // The restart forgets the slots before it, so the new node shows 0 until its window is full.
    const run_before = buildVoteCountMissedRepeated(11, 1) ++ buildVoteCountMissedRepeated(11, 4);
    const cases = [_]VoteCountMissedCase{
        .{
            .runs = &.{ &run_before, &buildVoteCountMissedRepeated(1, 2) },
            .vote_count_missed = 0,
            .increase = 3,
        },
        .{
            .runs = &.{ &run_before, &buildVoteCountMissedRepeated(10, 2) },
            .vote_count_missed = 0,
            .increase = 3,
        },
        .{
            .runs = &.{ &run_before, &buildVoteCountMissedRepeated(11, 2) },
            .vote_count_missed = 2,
            .increase = 3 + 2,
        },
        .{
            .runs = &.{ &buildVoteCountMissedRepeated(2, 1), &buildVoteCountMissedRepeated(10, 2) },
            .vote_count_missed = 0,
            .increase = 0,
        },
        .{
            .runs = &.{ &buildVoteCountMissedRepeated(2, 1), &buildVoteCountMissedRepeated(11, 2) },
            .vote_count_missed = 2,
            .increase = 2,
        },
    };
    try expectVoteCountMissed(&cases);
}

test "History.push when the increase of missed votes overflows" {
    comptime assert(sample_count_max == 11);
    const count_max = std.math.maxInt(u64);
    const cases = [_]VoteCountMissedCase{
        .{
            .runs = &.{&buildVoteCountMissedRepeated(11, 2)},
            .vote_count_missed = 2,
            .increase = count_max,
        },
        .{
            .runs = &.{&buildVoteCountMissedRepeated(11, 3)},
            .vote_count_missed = 3,
            .increase = null,
        },
        .{
            .runs = &.{&(buildVoteCountMissedRepeated(11, 3) ++
                buildVoteCountMissedRepeated(11, 4))},
            .vote_count_missed = 4,
            .increase = null,
        },
    };
    for (cases) |case| {
        var history: History = .empty;
        pushVoteCountMissedRuns(&history, &.{&buildVoteCountMissedRepeated(11, 0)});
        // No node counts this high, so the test sets the increase.
        history.vote_count_missed_increase = count_max - 2;
        pushVoteCountMissedRuns(&history, case.runs);
        try std.testing.expectEqual(case.vote_count_missed, history.vote_count_missed);
        try std.testing.expectEqual(case.increase, history.vote_count_missed_increase);
    }
}
