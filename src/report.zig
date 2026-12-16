//! This builds `Report`, everything shown in one tick, from `History`.

const std = @import("std");
const assert = std.debug.assert;
const buildSample = @import("history.zig").buildSample;
const constants = @import("constants.zig");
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
const Metrics = metrics.Metrics;
const Network = network.Network;
const Node = node.Node;
const Others = service.Others;
const Sample = @import("history.zig").Sample;
const Service = service.Service;
const Triedb = triedb.Triedb;
const Unit = service.Unit;
const UnitReading = @import("history.zig").UnitReading;

/// This fails the build unless the version starts with three numbers.
const montop_version = metrics.Version.parse(@import("build_zon").version).?;

/// This holds every value of one tick, with `null` for an unknown value.
pub const Report = struct {
    montop_version: metrics.Version,
    cpu: Cpu,
    memory: ?Memory,
    network: Network,
    triedb: Triedb,
    /// This is set only in the first `service_count_running` rows.
    services: [service.service_count]Service,
    service_count_running: u32,
    others: Others,
    node: ?Node,

    comptime {
        assert(@sizeOf(Report) == 1896);
    }

    pub fn fromHistory(history: *const History) Report {
        // Every tick pushes its sample before it builds its report.
        const sample = &history.sample_newest.?;
        const response_newest = if (history.response_newest) |*response| response else null;
        const metrics_newest = if (response_newest) |now| &now.metrics else &Metrics.empty;
        var report: Report = .{
            .montop_version = montop_version,
            .cpu = .fromSamples(history.cpuSamples(), .{
                .model = sample.cpu_model,
                .count = if (sample.proc_stat) |*proc_stat| proc_stat.cpu_count else null,
                .thread_count = sample.thread_count,
                .temperature_millicelsius = sample.cpu_temperature_millicelsius,
                .pressure_samples = history.cpuPressureSamples(),
            }),
            .memory = if (sample.meminfo) |*meminfo| .fromMeminfo(meminfo, .{
                .hugepage_count_free_2mib = sample.hugepage_count_free_2mib,
                .hugepage_count_free_1gib = sample.hugepage_count_free_1gib,
            }) else null,
            .network = .fromSamples(history.networkSamples(), .{
                .interface_name = sample.interface_name,
                .link_stats_increase = history.link_stats_increase,
                .udp_in_error_count = sample.udp_in_error_count,
                .udp_in_error_count_increase = history.udp_in_error_count_increase,
                .packet_count_lost_dataplane = node.calculatePacketCountLostDataplane(
                    metrics_newest,
                ),
                .packet_count_lost_dataplane_increase = node.calculatePacketCountLostDataplane(
                    &history.metrics_increase,
                ),
            }),
            .triedb = .fromSamples(history.diskStatSamples(), .{
                .disk_size_total = metrics_newest.get(.monad_triedb_disk_capacity_bytes),
                .disk_size_used = metrics_newest.get(.monad_triedb_disk_used_bytes),
            }),
            .services = undefined,
            .service_count_running = 0,
            .others = undefined,
            .node = if (response_newest) |now| .fromMetrics(now, .{
                .increase = &history.metrics_increase,
                .window_start = history.findMetricsWindowStart(),
                .block_change_uptime_us = history.block_change_uptime_us,
                .vote_count_missed = history.vote_count_missed,
                .vote_count_missed_increase = history.vote_count_missed_increase,
            }) else null,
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
                .pin_count = reading.pin_count,
                .memory_stat = reading.memory_stat,
                .thread_count = reading.thread_count,
            }) orelse continue;
            report.services[report.service_count_running] = row;
            report.service_count_running += 1;
        }
        service.sort(report.services[0..report.service_count_running]);
    }
};

const placeholders_one = placeholders: {
    var placeholders: [cpu.cpu_count_max]?cpu.FrequencyPlaceholders = @splat(null);
    placeholders[0] = .{ .scaling_min_freq = 600_000, .cpuinfo_min_freq = 400_000 };
    break :placeholders placeholders;
};

fn buildUnitReading(options: struct {
    usage_usec: u64,
    anon: u64,
    thread_count: u32,
    pin_count: ?u32,
}) UnitReading {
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
        .pin_count = options.pin_count,
    };
}

/// This builds a full sample whose counters grow by a fixed step per tick.
fn buildSampleKnown(tick: u64) Sample {
    assert(tick <= constants.sample_count_max);
    var sample = buildSample(tick * 250);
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
    sample.cpu_pressure_stall_us = 50_000 * tick;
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
    sample.interface_name = "enp4s0";
    sample.link_stats = .{
        .rx_bytes = 1000 * tick,
        .tx_bytes = 2000 * tick,
        .rx_errors = 5 + tick,
        .tx_errors = 0,
        .rx_dropped = 7 + 2 * tick,
        .tx_dropped = 0,
    };
    sample.udp_in_error_count = 100 + 4 * tick;
    sample.disk_stat = .{
        .read_ios = 100 * tick,
        .read_ticks = @intCast(50 * tick),
        .write_ios = 10 * tick,
        .write_sectors = 8 * tick,
        .write_ticks = @intCast(20 * tick),
    };
    sample.services.set(.monad_bft, buildUnitReading(.{
        .usage_usec = 125_000 * tick,
        .anon = 1 * stdx.MiB,
        .thread_count = 29,
        .pin_count = 4,
    }));
    sample.services.set(.monad_execution, buildUnitReading(.{
        .usage_usec = 250_000 * tick,
        .anon = 2 * stdx.MiB,
        .thread_count = 40,
        .pin_count = null,
    }));
    return sample;
}

fn buildResponseKnown(tick: u64) metrics.Response {
    comptime assert(constants.sample_count_max == 11);
    // The jump after tick 0 shows if the block time starts at the first response.
    const commit_count: u64 = if (tick == 0) 0 else 100 + tick;
    // The missed votes rise after tick 0, so the first full window gives 2 and the next gives 3.
    const vote_count_missed: u64 = if (tick == 0) 2 else 3;
    return metrics.buildResponse(&.{
        .{ .metric = .monad_total_uptime_us, .value = 10_000_000 + 250_000 * tick },
        // The last block arrives one step before the end, so it is 250 ms old.
        .{ .metric = .monad_execution_ledger_block_num, .value = 100 + @as(u64, @min(tick, 10)) },
        .{ .metric = .monad_execution_ledger_num_commits, .value = commit_count },
        .{ .metric = .monad_state_consensus_events_local_timeout, .value = 3 + 2 * tick },
        .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = 100 + tick },
        .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 0 },
        .{
            .metric = .monad_state_consensus_events_created_vote,
            .value = 101 + tick - vote_count_missed,
        },
        .{ .metric = .monad_dataplane_udp_total_send_errors, .value = 1000 + 5 * tick },
        .{ .metric = .monad_dataplane_udp_total_egress_messages_dropped, .value = 2000 + 6 * tick },
        // The sizes grow, so an older response gives other values.
        .{ .metric = .monad_triedb_disk_capacity_bytes, .value = 1000 + tick },
        .{ .metric = .monad_triedb_disk_used_bytes, .value = 400 + tick },
    });
}

/// This builds one tick more than a full window, so the increases span more than the window.
fn buildHistoryKnown() History {
    var history: History = .empty;
    for (0..constants.sample_count_max + 1) |tick| {
        const response = buildResponseKnown(tick);
        history.push(&buildSampleKnown(tick), .{ .response = &response });
    }
    return history;
}

test "Report.fromHistory" {
    const history = buildHistoryKnown();
    const report: Report = .fromHistory(&history);

    try std.testing.expectEqualDeep(Cpu{
        .model = "Ryzen 9 9955HX",
        .count = 2,
        .busy_count = 1600,
        // This is 500,000 µs of stall in the window of 2,500 ms.
        .pressure_percent = 2000,
        .frequency_ghz = 400,
        .temperature_celsius = 4500,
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
    try std.testing.expectEqualDeep(Network{
        .interface_name = "enp4s0",
        .receive_bytes_per_second = 4000,
        .send_bytes_per_second = 8000,
        .error_count = 16,
        .error_count_increase = 11,
        .drop_count = 29,
        .drop_count_increase = 22,
        .packet_count_lost = 16 + 29 + 144 + 1055 + 2066,
        .packet_count_lost_increase = 11 + 22 + 44 + 55 + 66,
    }, report.network);
    try std.testing.expectEqual(Triedb{
        .disk_size_total = 1011,
        .disk_size_used = 411,
        .reads_per_second = 400,
        .read_latency_us = 500,
        .read_latency_us_max = 500,
        .write_bytes_per_second = 16_384,
        .write_latency_us = 2000,
    }, report.triedb);
    try std.testing.expectEqualSlices(Service, &.{
        .{
            .unit = .monad_execution,
            .cpu_busy_count = 1000,
            .pin_count = null,
            .memory_size_used = 2 * stdx.MiB,
            .memory_size_cache = 4096,
            .thread_count = 40,
        },
        .{
            .unit = .monad_bft,
            .cpu_busy_count = 500,
            .pin_count = 4,
            .memory_size_used = 1 * stdx.MiB,
            .memory_size_cache = 4096,
            .thread_count = 29,
        },
    }, report.servicesRunning());
    try std.testing.expectEqual(Others{
        .cpu_busy_count = 100,
        .memory_size_used = 15_564 * stdx.KiB - 3 * stdx.MiB,
        .thread_count = 431,
    }, report.others);
}

test "Report.fromHistory when the node answers" {
    const history = buildHistoryKnown();
    const report: Report = .fromHistory(&history);

    const node_report = report.node.?;
    try std.testing.expectEqual(.mainnet, node_report.chain);
    try std.testing.expectEqual(110, node_report.block_number);
    try std.testing.expectEqual(250, node_report.block_age_ms);
    try std.testing.expectEqual(2500, node_report.block_time_ms);
    try std.testing.expectEqual(25, node_report.local_timeout_count);
    try std.testing.expectEqual(22, node_report.local_timeout_count_increase);
    try std.testing.expectEqual(3, node_report.vote_count_missed);
    try std.testing.expectEqual(1, node_report.vote_count_missed_increase);
}

test "Report.fromHistory when nothing is known" {
    var history: History = .empty;
    history.push(&buildSample(0), .{ .response = null });
    const report: Report = .fromHistory(&history);

    try std.testing.expectEqual(Cpu{
        .model = null,
        .count = null,
        .busy_count = null,
        .pressure_percent = null,
        .frequency_ghz = null,
        .temperature_celsius = null,
        .thread_count = null,
    }, report.cpu);
    try std.testing.expectEqual(null, report.memory);
    try std.testing.expectEqual(null, report.network.interface_name);
    try std.testing.expectEqual(null, report.network.error_count);
    try std.testing.expectEqual(null, report.network.packet_count_lost);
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
    const response = buildResponseKnown(0);
    history.push(&buildSampleKnown(0), .{ .response = &response });
    history.push(&buildSampleKnown(1), .{ .response = null });
    const report: Report = .fromHistory(&history);

    try std.testing.expectEqual(null, report.node);
    try std.testing.expectEqual(null, report.triedb.disk_size_total);
    try std.testing.expectEqual(null, report.triedb.disk_size_used);
    try std.testing.expectEqual(null, report.network.packet_count_lost);
    // The kernel's values do not depend on the node.
    try std.testing.expectEqual(400, report.triedb.reads_per_second);
}

test "Report.fromHistory when a unit is not running" {
    var history: History = .empty;
    var sample = buildSampleKnown(0);
    // A unit with closed files has no reading.
    sample.services.set(.monad_bft, null);
    // An empty unit has no tasks.
    sample.services.set(.monad_execution, buildUnitReading(.{
        .usage_usec = 0,
        .anon = 0,
        .thread_count = 0,
        .pin_count = null,
    }));
    // A later unit still gets the first row.
    sample.services.set(.monad_rpc, buildUnitReading(.{
        .usage_usec = 0,
        .anon = 0,
        .thread_count = 8,
        .pin_count = null,
    }));
    history.push(&sample, .{ .response = null });
    const report: Report = .fromHistory(&history);

    try std.testing.expectEqual(1, report.servicesRunning().len);
    try std.testing.expectEqual(.monad_rpc, report.servicesRunning()[0].unit);
    try std.testing.expectEqual(492, report.others.thread_count);
}
