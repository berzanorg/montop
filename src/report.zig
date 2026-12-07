//! This builds `Report`, everything montop shows in one tick, from `History`.

const std = @import("std");
const assert = std.debug.assert;
const cpu = @import("cpu.zig");
const memory = @import("memory.zig");
const metrics = @import("metrics.zig");
const network = @import("network.zig");
const node = @import("node.zig");
const service = @import("service.zig");
const stdx = @import("stdx.zig");
const triedb = @import("triedb.zig");
const Cpu = cpu.Cpu;
const History = @import("history.zig").History;
const Memory = memory.Memory;
const Network = network.Network;
const Node = node.Node;
const Others = service.Others;
const Sample = @import("history.zig").Sample;
const Service = service.Service;
const Triedb = triedb.Triedb;
const Unit = service.Unit;
const UnitReading = @import("history.zig").UnitReading;

// The build fails unless the version starts with three numbers.
const montop_version = metrics.Version.parse(@import("build_zon").version).?;

/// This holds every value of one tick, with `null` for an unknown value.
pub const Report = struct {
    montop_version: metrics.Version,
    cpu: Cpu,
    memory: ?Memory,
    network: Network,
    triedb: Triedb,
    /// This is set only in the first `service_count_running` rows, busiest first.
    services: [service.service_count]Service,
    service_count_running: u32,
    others: Others,
    node: ?Node,

    comptime {
        assert(@sizeOf(Report) == 1696);
    }

    pub fn fromHistory(history: *const History) Report {
        // Every tick pushes its sample before it builds its report.
        const sample = &history.sample_newest.?;
        var report: Report = .{
            .montop_version = montop_version,
            .cpu = .fromSamples(history.cpuSamples(), .{
                .model = sample.cpu_model,
                .count = if (sample.proc_stat) |*proc_stat| proc_stat.cpu_count else null,
                .thread_count = sample.thread_count,
                .temperature_millicelsius = sample.cpu_temperature_millicelsius,
            }),
            .memory = if (sample.meminfo) |*meminfo| .fromMeminfo(meminfo, .{
                .hugepage_count_free_2mib = sample.hugepage_count_free_2mib,
                .hugepage_count_free_1gib = sample.hugepage_count_free_1gib,
            }) else null,
            .network = .fromSamples(history.networkSamples(), .{
                .baseline = history.link_stats_baseline,
            }),
            .triedb = triedbFromHistory(history),
            .services = undefined,
            .service_count_running = 0,
            .others = undefined,
            .node = nodeFromHistory(history),
        };
        report.addServices(history, sample);
        report.others = .fromServices(report.servicesRunning(), .{
            .cpu_busy_count = report.cpu.busy_count,
            .memory_size_used = if (report.memory) |machine_memory|
                machine_memory.size_used
            else
                null,
            .thread_count = report.cpu.thread_count,
        });
        return report;
    }

    /// This returns the rows of the running units, busiest first.
    pub fn servicesRunning(report: *const Report) []const Service {
        return report.services[0..report.service_count_running];
    }

    fn addServices(report: *Report, history: *const History, sample: *const Sample) void {
        assert(report.service_count_running == 0);
        for (std.enums.values(Unit), sample.services.values) |unit, unit_reading| {
            const reading = unit_reading orelse continue;
            const row = Service.fromSamples(unit, history.serviceSamples(unit), .{
                .memory_stat = reading.memory_stat,
                .thread_count = reading.thread_count,
            }) orelse continue;
            report.services[report.service_count_running] = row;
            report.service_count_running += 1;
        }
        service.sort(report.services[0..report.service_count_running]);
    }
};

/// This takes the sizes from the node and the rates from the kernel.
fn triedbFromHistory(history: *const History) Triedb {
    const metrics_newest = if (history.response_newest) |*response| &response.metrics else null;
    return .fromSamples(history.diskStatSamples(), .{
        .disk_size_total = if (metrics_newest) |now|
            now.get(.monad_triedb_disk_capacity_bytes)
        else
            null,
        .disk_size_used = if (metrics_newest) |now|
            now.get(.monad_triedb_disk_used_bytes)
        else
            null,
    });
}

/// This returns `null` without a response in this tick.
fn nodeFromHistory(history: *const History) ?Node {
    const response = if (history.response_newest) |*response| response else return null;
    return .fromMetrics(response, .{
        .baseline = &history.metrics_baseline,
        .window_start = history.metricsWindowStart(),
        .block_change_uptime_us = history.block_change_uptime_us,
    });
}

const placeholders_none: [cpu.cpu_count_max]?cpu.FrequencyPlaceholders = @splat(null);

const placeholders_one = placeholders: {
    var placeholders = placeholders_none;
    placeholders[0] = .{ .scaling_min_freq = 600_000, .cpuinfo_min_freq = 400_000 };
    break :placeholders placeholders;
};

fn sampleUnknown(time_ms: u64) Sample {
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

fn unitReading(options: struct { usage_usec: u64, anon: u64, thread_count: u32 }) UnitReading {
    return .{
        .usage_usec = options.usage_usec,
        .memory_stat = .{
            .anon = options.anon,
            .file = 4096,
            .kernel = 0,
            .sock = 0,
            .shmem = 0,
            .slab_reclaimable = 0,
        },
        .thread_count = options.thread_count,
    };
}

/// This is a sample with every source, whose counters grow by the same step in every tick.
fn sampleKnown(tick: u32) Sample {
    var sample = sampleUnknown(tick * 250);
    sample.cpu_model = "Ryzen 9 9955HX";
    sample.frequency_placeholders = &placeholders_one;
    var cpu_time_ticks_busy: [cpu.cpu_count_max]?u64 = @splat(null);
    cpu_time_ticks_busy[0] = 25 * tick;
    cpu_time_ticks_busy[1] = 15 * tick;
    sample.proc_stat = .{
        .time_ticks_busy = 40 * tick,
        .time_ticks_total = 50 * tick,
        .cpu_count = 2,
        .cpu_time_ticks_busy = cpu_time_ticks_busy,
    };
    sample.thread_count = 500;
    sample.cpu_frequencies_khz[0] = 4_000_000;
    sample.cpu_temperature_millicelsius = 45_000;
    sample.meminfo = .{
        .MemTotal = 20_000,
        .MemFree = 100,
        .Buffers = 50,
        .Cached = 200,
        .SwapTotal = 40,
        .SwapFree = 30,
        .Shmem = 20,
        .SReclaimable = 10,
        .Hugetlb = 4096,
    };
    sample.hugepage_count_free_2mib = 1;
    sample.hugepage_count_free_1gib = 0;
    sample.interface_index = 2;
    sample.link_stats = .{
        .rx_packets = 0,
        .tx_packets = 0,
        .rx_bytes = 1000 * tick,
        .tx_bytes = 2000 * tick,
        .rx_errors = 5 + tick,
        .tx_errors = 0,
        .rx_dropped = 7 + 2 * tick,
        .tx_dropped = 0,
    };
    sample.disk_stat = .{
        .read_ios = 100 * tick,
        .read_ticks = 50 * tick,
        .write_ios = 10 * tick,
        .write_sectors = 8 * tick,
        .write_ticks = 20 * tick,
    };
    sample.services.set(.monad_bft, unitReading(.{
        .usage_usec = 125_000 * tick,
        .anon = 1 * stdx.MiB,
        .thread_count = 29,
    }));
    sample.services.set(.monad_execution, unitReading(.{
        .usage_usec = 250_000 * tick,
        .anon = 2 * stdx.MiB,
        .thread_count = 40,
    }));
    return sample;
}

fn responseKnown(tick: u32) metrics.Response {
    var response: metrics.Response = .{
        .metrics = .{ .values = .initFill(0), .present = .empty },
        .chain = .mainnet,
        .service_version = null,
    };
    const values = [_]struct { metrics.Metric, u64 }{
        .{ .monad_total_uptime_us, 10_000_000 + 250_000 * tick },
        // The block number last changes in tick 12.
        .{ .monad_execution_ledger_block_num, 100 + @as(u64, @min(tick, 12)) },
        // The jump after tick 0 shows if the block time starts at the baseline.
        .{ .monad_execution_ledger_num_commits, if (tick == 0) 0 else 100 + tick },
        .{ .monad_state_consensus_events_local_timeout, 3 + 2 * tick },
        // The sizes grow, so an older response gives other values.
        .{ .monad_triedb_disk_capacity_bytes, 1000 + tick },
        .{ .monad_triedb_disk_used_bytes, 400 + tick },
    };
    for (values) |metric_value| {
        const metric, const value = metric_value;
        response.metrics.values.set(metric, value);
        response.metrics.present.insert(metric);
    }
    return response;
}

test "Report.fromHistory" {
    // One tick more than the window holds, so a baseline differs from the window's start.
    var history: History = .empty;
    var tick: u32 = 0;
    while (tick < 14) : (tick += 1) {
        const response = responseKnown(tick);
        history.push(&sampleKnown(tick), .{ .response = &response });
    }
    const report: Report = .fromHistory(&history);

    try std.testing.expectEqualDeep(Cpu{
        .model = "Ryzen 9 9955HX",
        .count = 2,
        .busy_count = 160,
        .frequency_ghz = 400,
        .temperature_millicelsius = 45_000,
        .thread_count = 500,
    }, report.cpu);
    try std.testing.expectEqual(Memory{
        .size_total = 20_000 * stdx.KiB,
        .size_used = 15_564 * stdx.KiB,
        .size_cache = 240 * stdx.KiB,
        .size_free = 100 * stdx.KiB,
        .hugepage_size_total = 4 * stdx.MiB,
        .hugepage_size_used = 2 * stdx.MiB,
        .swap_size_total = 40 * stdx.KiB,
        .swap_size_used = 10 * stdx.KiB,
    }, report.memory.?);
    try std.testing.expectEqual(Network{
        .receive_bytes_per_second = 4000,
        .send_bytes_per_second = 8000,
        .error_count = 18,
        .error_count_increase = 13,
        .drop_count = 33,
        .drop_count_increase = 26,
    }, report.network);
    try std.testing.expectEqual(Triedb{
        .disk_size_total = 1013,
        .disk_size_used = 413,
        .reads_per_second = 400,
        .read_latency_us = 500,
        .read_latency_us_max = 500,
        .write_bytes_per_second = 16_384,
        .write_latency_us = 2000,
    }, report.triedb);
    try std.testing.expectEqualSlices(Service, &.{
        .{
            .unit = .monad_execution,
            .cpu_busy_count = 100,
            .memory_size_used = 2 * stdx.MiB,
            .memory_size_cache = 4096,
            .thread_count = 40,
        },
        .{
            .unit = .monad_bft,
            .cpu_busy_count = 50,
            .memory_size_used = 1 * stdx.MiB,
            .memory_size_cache = 4096,
            .thread_count = 29,
        },
    }, report.servicesRunning());
    try std.testing.expectEqual(Others{
        .cpu_busy_count = 10,
        .memory_size_used = 15_564 * stdx.KiB - 3 * stdx.MiB,
        .thread_count = 431,
    }, report.others);

    const node_report = report.node.?;
    try std.testing.expectEqual(.mainnet, node_report.chain);
    try std.testing.expectEqual(112, node_report.block_number);
    try std.testing.expectEqual(250, node_report.block_age_ms);
    // This is 250.0 ms.
    try std.testing.expectEqual(2500, node_report.block_time_ms);
    try std.testing.expectEqual(29, node_report.local_timeout_count);
    try std.testing.expectEqual(26, node_report.local_timeout_count_increase);
}

test "Report.fromHistory when nothing is known" {
    var history: History = .empty;
    history.push(&sampleUnknown(0), .{ .response = null });
    const report: Report = .fromHistory(&history);

    try std.testing.expectEqual(Cpu{
        .model = null,
        .count = null,
        .busy_count = null,
        .frequency_ghz = null,
        .temperature_millicelsius = null,
        .thread_count = null,
    }, report.cpu);
    try std.testing.expectEqual(null, report.memory);
    try std.testing.expectEqual(null, report.network.error_count);
    try std.testing.expectEqual(null, report.triedb.disk_size_total);
    try std.testing.expectEqual(0, report.servicesRunning().len);
    try std.testing.expectEqual(Others{
        .cpu_busy_count = null,
        .memory_size_used = null,
        .thread_count = null,
    }, report.others);
    try std.testing.expectEqual(null, report.node);
}

test "Report.fromHistory when the response is missing" {
    var history: History = .empty;
    const response = responseKnown(0);
    history.push(&sampleKnown(0), .{ .response = &response });
    history.push(&sampleKnown(1), .{ .response = null });
    const report: Report = .fromHistory(&history);

    try std.testing.expectEqual(null, report.node);
    try std.testing.expectEqual(null, report.triedb.disk_size_total);
    try std.testing.expectEqual(null, report.triedb.disk_size_used);
    // The kernel's values do not depend on the node.
    try std.testing.expectEqual(400, report.triedb.reads_per_second);
}

test "Report.fromHistory when a unit is not running" {
    var history: History = .empty;
    var sample = sampleKnown(0);
    // A unit with closed files has no reading.
    sample.services.set(.monad_bft, null);
    // An empty unit has no tasks.
    sample.services.set(.monad_execution, unitReading(.{
        .usage_usec = 0,
        .anon = 0,
        .thread_count = 0,
    }));
    // A later unit still gets the first row.
    sample.services.set(.monad_rpc, unitReading(.{
        .usage_usec = 0,
        .anon = 0,
        .thread_count = 8,
    }));
    history.push(&sample, .{ .response = null });
    const report: Report = .fromHistory(&history);

    try std.testing.expectEqual(1, report.servicesRunning().len);
    try std.testing.expectEqual(.monad_rpc, report.servicesRunning()[0].unit);
    try std.testing.expectEqual(492, report.others.thread_count);
}
