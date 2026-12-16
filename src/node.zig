//! This turns the node's metrics response into `Chain` and `Node`.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const stdx = @import("stdx.zig");
const metrics = @import("metrics.zig");
const Metric = metrics.Metric;
const Metrics = metrics.Metrics;

/// This makes 3002 mean 300.2 ms.
pub const block_time_ms_scale = 1;

/// This makes 13333 mean 1333.3 transactions per second.
pub const transactions_per_second_scale = 1;

pub const Chain = struct {
    name: ?metrics.ChainName,
    block_number: ?u64,
    block_time_ms: ?u64,
    timeout_count: ?u64,
    timeout_count_increase: ?u64,
    transactions_per_second: ?u64,

    comptime {
        assert(@sizeOf(Chain) == 88);
    }

    pub fn fromMetrics(response: *const metrics.Response, options: struct {
        increase: *const Metrics,
        window_start: ?*const Metrics,
    }) Chain {
        const now = &response.metrics;
        const window: Window = .{ .start = options.window_start, .end = now };
        const timeout_count = now.get(.monad_state_consensus_events_enter_new_round_tc);
        return .{
            .name = response.chain_name,
            .block_number = now.get(.monad_execution_ledger_block_num),
            .block_time_ms = calculateBlockTimeMs(window),
            .timeout_count = timeout_count,
            .timeout_count_increase = if (timeout_count == null)
                null
            else
                options.increase.get(.monad_state_consensus_events_enter_new_round_tc),
            .transactions_per_second = calculateTransactionsPerSecond(window),
        };
    }
};

/// Each `_count` with an `_increase` is a total since the node started.
/// Each `_increase` is its count's growth in this session, summed across resets.
pub const Node = struct {
    role: ?Role,
    status: ?Status,
    version: ?metrics.Version,
    uptime_us: u64,
    block_age_ms: ?u64,
    statesync_block_count_remaining: ?u64,
    block_source_count: ?u32,
    vote_count_missed: ?u64,
    vote_count_missed_increase: ?u64,
    lead_percent: ?u64,
    stake_percent: ?u16,

    const Role = enum { full_node, validator };
    const Status = enum { starting, statesync, live };

    comptime {
        assert(@sizeOf(Node) == 112);
    }

    pub fn fromMetrics(response: *const metrics.Response, options: struct {
        block_change_uptime_us: ?u64,
        vote_count_missed: ?u64,
        vote_count_missed_increase: ?u64,
    }) Node {
        const now = &response.metrics;
        // A response from `metrics.parse` always has an uptime.
        const uptime_us = now.get(.monad_total_uptime_us).?;
        const status = chooseStatus(now);
        const vote_count_missed = if (now.calculateVoteCountMissed() == null)
            null
        else
            options.vote_count_missed;
        // Basis points are already hundredths of a percent, so `stake_percent` needs no scaling.
        comptime assert(constants.percent_scale == 2);
        var node: Node = .{
            .role = chooseRole(now),
            .status = status,
            .version = response.service_version,
            .uptime_us = uptime_us,
            .block_age_ms = calculateBlockAgeMs(.{
                .uptime_us = uptime_us,
                .block_change_uptime_us = options.block_change_uptime_us,
            }),
            .statesync_block_count_remaining = calculateStatesyncBlockCountRemaining(now, status),
            .block_source_count = narrow(
                u32,
                now.get(.monad_bft_raptorcast_secondary_client_num_current_groups),
            ),
            .vote_count_missed = vote_count_missed,
            .vote_count_missed_increase = if (vote_count_missed == null)
                null
            else
                options.vote_count_missed_increase,
            .lead_percent = calculateLeadPercent(now),
            .stake_percent = narrow(u16, now.get(.monad_state_node_state_self_stake_bps)),
        };
        node.clearOtherRole();
        return node;
    }

    fn clearOtherRole(node: *Node) void {
        if (node.role != .validator) {
            node.lead_percent = null;
            node.stake_percent = null;
        }
        if (node.role != .full_node) node.block_source_count = null;
    }
};

fn getSyncing(now: *const Metrics) ?bool {
    const syncing = now.get(.monad_statesync_syncing) orelse return null;
    return switch (syncing) {
        0 => false,
        1 => true,
        else => null,
    };
}

fn chooseRole(now: *const Metrics) ?Node.Role {
    // A validator reads as a full node until a new round sets its stake (`monad-state/src/lib.rs`).
    const stake_bps = now.get(.monad_state_node_state_self_stake_bps) orelse return null;
    if (stake_bps > 0) return .validator;
    // The stake reads 0 while syncing (`monad-state/src/lib.rs`).
    const syncing = getSyncing(now) orelse return null;
    return if (syncing) null else .full_node;
}

fn chooseStatus(now: *const Metrics) ?Node.Status {
    const syncing = getSyncing(now) orelse return null;
    if (syncing) {
        // Syncing is 1 from the start, before any target (`monad-statesync-executor/src/lib.rs`).
        const target = now.get(.monad_statesync_last_target) orelse return null;
        return if (target > 0) .statesync else .starting;
    }
    const block_number = now.get(.monad_execution_ledger_block_num) orelse return null;
    return if (block_number > 0) .live else .starting;
}

fn calculateStatesyncBlockCountRemaining(now: *const Metrics, status: ?Node.Status) ?u64 {
    if (status != .statesync) return null;
    const target = now.get(.monad_statesync_last_target) orelse return null;
    const progress = now.get(.monad_statesync_progress_estimate) orelse return null;
    return std.math.sub(u64, target, progress) catch null;
}

const Window = struct {
    start: ?*const Metrics,
    end: *const Metrics,

    fn calculateGrowth(window: Window, metric: Metric) ?u64 {
        const metrics_earlier = window.start orelse return null;
        const count_earlier = metrics_earlier.get(metric) orelse return null;
        const count_later = window.end.get(metric) orelse return null;
        return std.math.sub(u64, count_later, count_earlier) catch null;
    }
};

fn calculateBlockTimeMs(window: Window) ?u64 {
    const elapsed_us = window.calculateGrowth(.monad_total_uptime_us) orelse return null;
    const commit_count =
        window.calculateGrowth(.monad_execution_ledger_num_commits) orelse return null;
    if (elapsed_us == 0 or commit_count == 0) return null;
    const unit_us = comptime std.time.us_per_ms / std.math.pow(u64, 10, block_time_ms_scale);
    comptime assert(unit_us > 0);
    return elapsed_us / unit_us / commit_count;
}

fn calculateTransactionsPerSecond(window: Window) ?u64 {
    const window_start = window.start orelse return null;
    return stdx.calculatePerSecond(.{
        .earlier = window_start.get(.monad_execution_ledger_num_tx_commits) orelse return null,
        .later = window.end.get(.monad_execution_ledger_num_tx_commits) orelse return null,
        .elapsed_us = window.calculateGrowth(.monad_total_uptime_us) orelse return null,
        .scale = transactions_per_second_scale,
    });
}

fn calculateBlockAgeMs(options: struct { uptime_us: u64, block_change_uptime_us: ?u64 }) ?u64 {
    const block_change_uptime_us = options.block_change_uptime_us orelse return null;
    assert(block_change_uptime_us <= options.uptime_us);
    return (options.uptime_us - block_change_uptime_us) / std.time.us_per_ms;
}

fn calculateLeadPercent(now: *const Metrics) ?u64 {
    const proposal_count =
        now.get(.monad_state_consensus_events_creating_proposal) orelse return null;
    const qc_count = now.get(.monad_state_consensus_events_enter_new_round_qc) orelse return null;
    const tc_count = now.get(.monad_state_consensus_events_enter_new_round_tc) orelse return null;
    // Monad does not count the node's first round (`monad-consensus/src/pacemaker.rs`).
    const round_count = @as(u128, qc_count) + tc_count + 1;
    if (proposal_count > round_count) return null;
    const percent = @as(u128, proposal_count) * constants.hundred_percent / round_count;
    assert(percent <= constants.hundred_percent);
    return @intCast(percent);
}

/// Receive errors are left out, as Monad counts a retry as one (`monad-dataplane/src/udp.rs`).
pub fn calculatePacketCountLostDataplane(counts: *const Metrics) ?u64 {
    return stdx.calculateSum(&.{
        counts.get(.monad_dataplane_udp_total_send_errors),
        counts.get(.monad_dataplane_udp_total_egress_messages_dropped),
    });
}

fn narrow(comptime T: type, value: ?u64) ?T {
    return std.math.cast(T, value orelse return null);
}

const full_node_values = [_]metrics.MetricValue{
    .{ .metric = .monad_total_uptime_us, .value = 412328239137 },
    .{ .metric = .monad_execution_ledger_block_num, .value = 126006777 },
    .{ .metric = .monad_execution_ledger_num_commits, .value = 1362987 },
    .{ .metric = .monad_execution_ledger_num_tx_commits, .value = 47171157 },
    .{ .metric = .monad_statesync_syncing, .value = 0 },
    .{ .metric = .monad_statesync_last_target, .value = 0 },
    .{ .metric = .monad_statesync_progress_estimate, .value = 0 },
    .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = 1362166 },
    .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 1768 },
    .{ .metric = .monad_state_consensus_events_created_vote, .value = 1358949 },
    .{ .metric = .monad_state_consensus_events_creating_proposal, .value = 0 },
    .{ .metric = .monad_state_node_state_self_stake_bps, .value = 0 },
    .{ .metric = .monad_bft_raptorcast_secondary_client_num_current_groups, .value = 3 },
    .{ .metric = .monad_dataplane_udp_total_send_errors, .value = 0 },
    .{ .metric = .monad_dataplane_udp_total_egress_messages_dropped, .value = 0 },
};

fn buildNode(response: *const metrics.Response) Node {
    return .fromMetrics(response, .{
        .block_change_uptime_us = null,
        .vote_count_missed = null,
        .vote_count_missed_increase = null,
    });
}

fn buildMetricsRandom(random: std.Random) Metrics {
    var result: Metrics = .empty;
    for (std.enums.values(Metric)) |metric| {
        if (random.boolean()) continue;
        const value = if (random.boolean()) random.uintAtMost(u64, 3) else random.int(u64);
        result.set(metric, value);
    }
    result.present.insert(.monad_total_uptime_us);
    return result;
}

test "Chain.fromMetrics" {
    const response = metrics.buildResponse(&full_node_values);
    var increase: Metrics = .zeroes;
    increase.values.set(.monad_state_consensus_events_enter_new_round_tc, 5);
    var window_start = response.metrics;
    window_start.values.set(.monad_total_uptime_us, 412328239137 - 3_000_000);
    window_start.values.set(.monad_execution_ledger_num_commits, 1362987 - 10);
    window_start.values.set(.monad_execution_ledger_num_tx_commits, 47171157 - 4000);

    const chain = Chain.fromMetrics(&response, .{
        .increase = &increase,
        .window_start = &window_start,
    });
    try std.testing.expectEqual(Chain{
        .name = .mainnet,
        .block_number = 126006777,
        .block_time_ms = 3000,
        .timeout_count = 1768,
        .timeout_count_increase = 5,
        .transactions_per_second = 13333,
    }, chain);
}

test "Chain.fromMetrics when the window is missing" {
    const response = metrics.buildResponse(&full_node_values);
    const chain = Chain.fromMetrics(&response, .{ .increase = &.zeroes, .window_start = null });
    try std.testing.expectEqual(null, chain.block_time_ms);
    try std.testing.expectEqual(null, chain.transactions_per_second);
}

test "Chain.fromMetrics when no time has passed" {
    const response = metrics.buildResponse(&full_node_values);
    var window_start = response.metrics;
    window_start.values.set(.monad_execution_ledger_num_commits, 1362987 - 10);
    window_start.values.set(.monad_execution_ledger_num_tx_commits, 47171157 - 4000);
    const chain = Chain.fromMetrics(&response, .{
        .increase = &.zeroes,
        .window_start = &window_start,
    });
    try std.testing.expectEqual(null, chain.block_time_ms);
    try std.testing.expectEqual(null, chain.transactions_per_second);
}

test "Chain.fromMetrics when no block was committed" {
    const response = metrics.buildResponse(&full_node_values);
    var window_start = response.metrics;
    window_start.values.set(.monad_total_uptime_us, 412328239137 - 3_000_000);
    const chain = Chain.fromMetrics(&response, .{
        .increase = &.zeroes,
        .window_start = &window_start,
    });
    try std.testing.expectEqual(null, chain.block_time_ms);
}

test "Chain.fromMetrics when no transaction was committed" {
    const response = metrics.buildResponse(&full_node_values);
    var window_start = response.metrics;
    window_start.values.set(.monad_total_uptime_us, 412328239137 - 3_000_000);
    window_start.values.set(.monad_execution_ledger_num_commits, 1362987 - 10);
    const chain = Chain.fromMetrics(&response, .{
        .increase = &.zeroes,
        .window_start = &window_start,
    });
    try std.testing.expectEqual(0, chain.transactions_per_second);
}

test "Chain.fromMetrics when the increase is unknown" {
    var response = metrics.buildResponse(&full_node_values);
    {
        var increase: Metrics = .zeroes;
        increase.present.remove(.monad_state_consensus_events_enter_new_round_tc);
        const chain = Chain.fromMetrics(&response, .{
            .increase = &increase,
            .window_start = null,
        });
        try std.testing.expectEqual(1768, chain.timeout_count);
        try std.testing.expectEqual(null, chain.timeout_count_increase);
    }
    {
        response.metrics.present.remove(.monad_state_consensus_events_enter_new_round_tc);
        const chain = Chain.fromMetrics(&response, .{
            .increase = &.zeroes,
            .window_start = null,
        });
        try std.testing.expectEqual(null, chain.timeout_count);
        try std.testing.expectEqual(null, chain.timeout_count_increase);
    }
}

test "Chain.fromMetrics when the metrics are random" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    for (0..10_000) |_| {
        const response: metrics.Response = .{
            .metrics = buildMetricsRandom(random),
            .chain_name = null,
            .service_version = null,
        };
        const increase = buildMetricsRandom(random);
        const window_start = buildMetricsRandom(random);
        const chain = Chain.fromMetrics(&response, .{
            .increase = &increase,
            .window_start = if (random.boolean()) &window_start else null,
        });
        if (chain.timeout_count == null) {
            try std.testing.expectEqual(null, chain.timeout_count_increase);
        }
    }
}

test "Node.fromMetrics" {
    const response = metrics.buildResponse(&full_node_values);

    const node = Node.fromMetrics(&response, .{
        .block_change_uptime_us = 412328239137 - 120_000,
        .vote_count_missed = 7,
        .vote_count_missed_increase = 2,
    });
    try std.testing.expectEqual(Node{
        .role = .full_node,
        .status = .live,
        .version = null,
        .uptime_us = 412328239137,
        .block_age_ms = 120,
        .statesync_block_count_remaining = null,
        .block_source_count = 3,
        .vote_count_missed = 7,
        .vote_count_missed_increase = 2,
        .lead_percent = null,
        .stake_percent = null,
    }, node);
}

test "Node.fromMetrics when the node is a validator" {
    const response = metrics.buildResponse(&.{
        .{ .metric = .monad_statesync_syncing, .value = 0 },
        .{ .metric = .monad_state_node_state_self_stake_bps, .value = 120 },
        .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = 89 },
        .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 10 },
        .{ .metric = .monad_state_consensus_events_creating_proposal, .value = 5 },
        .{ .metric = .monad_bft_raptorcast_secondary_client_num_current_groups, .value = 4 },
    });
    const node = buildNode(&response);
    try std.testing.expectEqual(.validator, node.role);
    try std.testing.expectEqual(500, node.lead_percent);
    try std.testing.expectEqual(120, node.stake_percent);
    try std.testing.expectEqual(null, node.block_source_count);
}

test "Node.fromMetrics when the stake or syncing differs" {
    const cases = [_]struct {
        stake: ?u64,
        syncing: ?u64,
        role: ?Node.Role,
    }{
        .{ .stake = 0, .syncing = 0, .role = .full_node },
        .{ .stake = 0, .syncing = 1, .role = null },
        .{ .stake = 0, .syncing = 2, .role = null },
        .{ .stake = 0, .syncing = null, .role = null },
        .{ .stake = 1, .syncing = 0, .role = .validator },
        .{ .stake = null, .syncing = 0, .role = null },
    };
    for (cases) |case| {
        const response = metrics.buildResponse(&.{
            .{ .metric = .monad_state_node_state_self_stake_bps, .value = case.stake },
            .{ .metric = .monad_statesync_syncing, .value = case.syncing },
        });
        const node = buildNode(&response);
        try std.testing.expectEqual(case.role, node.role);
    }
}

test "Node.fromMetrics when statesync is not running" {
    const cases = [_]struct {
        syncing: ?u64,
        target: ?u64,
        block: ?u64,
        status: ?Node.Status,
    }{
        .{ .syncing = 0, .target = null, .block = null, .status = null },
        .{ .syncing = 0, .target = null, .block = 0, .status = .starting },
        .{ .syncing = 0, .target = null, .block = 7, .status = .live },
        .{ .syncing = 2, .target = null, .block = 7, .status = null },
        .{ .syncing = 2, .target = 500, .block = null, .status = null },
        .{ .syncing = null, .target = null, .block = 7, .status = null },
    };
    for (cases) |case| {
        const response = metrics.buildResponse(&.{
            .{ .metric = .monad_statesync_syncing, .value = case.syncing },
            .{ .metric = .monad_statesync_last_target, .value = case.target },
            .{ .metric = .monad_execution_ledger_block_num, .value = case.block },
        });
        const node = buildNode(&response);
        try std.testing.expectEqual(case.status, node.status);
        try std.testing.expectEqual(null, node.statesync_block_count_remaining);
    }
}

test "Node.fromMetrics when statesync runs" {
    const cases = [_]struct {
        target: ?u64,
        progress: ?u64,
        status: ?Node.Status,
        block_count_remaining: ?u64,
    }{
        .{ .target = null, .progress = null, .status = null, .block_count_remaining = null },
        .{ .target = 0, .progress = null, .status = .starting, .block_count_remaining = null },
        .{ .target = 1, .progress = 0, .status = .statesync, .block_count_remaining = 1 },
        .{ .target = 500, .progress = 200, .status = .statesync, .block_count_remaining = 300 },
        .{ .target = 500, .progress = 500, .status = .statesync, .block_count_remaining = 0 },
        .{ .target = 500, .progress = 600, .status = .statesync, .block_count_remaining = null },
    };
    for (cases) |case| {
        const response = metrics.buildResponse(&.{
            .{ .metric = .monad_statesync_syncing, .value = 1 },
            .{ .metric = .monad_statesync_last_target, .value = case.target },
            .{ .metric = .monad_statesync_progress_estimate, .value = case.progress },
        });
        const node = buildNode(&response);
        try std.testing.expectEqual(case.status, node.status);
        try std.testing.expectEqual(
            case.block_count_remaining,
            node.statesync_block_count_remaining,
        );
    }
}

test "Node.fromMetrics when the missed votes are unknown" {
    const response_counted = metrics.buildResponse(&.{
        .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = 10 },
        .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 2 },
        .{ .metric = .monad_state_consensus_events_created_vote, .value = 13 },
    });
    const response_uncounted = metrics.buildResponse(&.{});
    const cases = [_]struct {
        response: *const metrics.Response,
        vote_count_missed_option: ?u64,
        vote_count_missed: ?u64,
        increase: ?u64,
    }{
        .{
            .response = &response_uncounted,
            .vote_count_missed_option = 0,
            .vote_count_missed = null,
            .increase = null,
        },
        .{
            .response = &response_counted,
            .vote_count_missed_option = null,
            .vote_count_missed = null,
            .increase = null,
        },
        .{
            .response = &response_counted,
            .vote_count_missed_option = 0,
            .vote_count_missed = 0,
            .increase = 4,
        },
    };
    for (cases) |case| {
        const node = Node.fromMetrics(case.response, .{
            .block_change_uptime_us = null,
            .vote_count_missed = case.vote_count_missed_option,
            .vote_count_missed_increase = 4,
        });
        try std.testing.expectEqual(case.vote_count_missed, node.vote_count_missed);
        try std.testing.expectEqual(case.increase, node.vote_count_missed_increase);
    }
}

test "Node.fromMetrics when the block is new or unknown" {
    const uptime_us = 412328239137;
    const cases = [_]struct { block_change_uptime_us: ?u64, block_age_ms: ?u64 }{
        .{ .block_change_uptime_us = null, .block_age_ms = null },
        .{ .block_change_uptime_us = uptime_us, .block_age_ms = 0 },
        .{ .block_change_uptime_us = uptime_us - 999, .block_age_ms = 0 },
        .{ .block_change_uptime_us = uptime_us - 1000, .block_age_ms = 1 },
    };
    for (cases) |case| {
        const response = metrics.buildResponse(&full_node_values);
        const node = Node.fromMetrics(&response, .{
            .block_change_uptime_us = case.block_change_uptime_us,
            .vote_count_missed = null,
            .vote_count_missed_increase = null,
        });
        try std.testing.expectEqual(case.block_age_ms, node.block_age_ms);
    }
}

test "Node.fromMetrics when there are more proposals than rounds" {
    const cases = [_]struct { proposal_count: u64, lead_percent: ?u64 }{
        .{ .proposal_count = 1, .lead_percent = 10000 },
        .{ .proposal_count = 2, .lead_percent = null },
    };
    for (cases) |case| {
        const response = metrics.buildResponse(&.{
            .{ .metric = .monad_state_node_state_self_stake_bps, .value = 120 },
            .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = 0 },
            .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 0 },
            .{
                .metric = .monad_state_consensus_events_creating_proposal,
                .value = case.proposal_count,
            },
        });
        try std.testing.expectEqual(case.lead_percent, buildNode(&response).lead_percent);
    }
}

test "Node.fromMetrics when a value is too big" {
    var response = metrics.buildResponse(&full_node_values);
    const groups: Metric = .monad_bft_raptorcast_secondary_client_num_current_groups;
    response.metrics.values.set(groups, std.math.maxInt(u32));
    try std.testing.expectEqual(std.math.maxInt(u32), buildNode(&response).block_source_count);
    response.metrics.values.set(groups, 1 << 32);
    try std.testing.expectEqual(null, buildNode(&response).block_source_count);

    response.metrics.values.set(.monad_state_node_state_self_stake_bps, std.math.maxInt(u16));
    const count_max = std.math.maxInt(u64);
    response.metrics.values.set(.monad_state_consensus_events_enter_new_round_qc, count_max);
    response.metrics.values.set(.monad_state_consensus_events_enter_new_round_tc, count_max);
    response.metrics.values.set(.monad_state_consensus_events_creating_proposal, count_max);
    const node_max = buildNode(&response);
    try std.testing.expectEqual(std.math.maxInt(u16), node_max.stake_percent);
    try std.testing.expectEqual(4999, node_max.lead_percent);

    response.metrics.values.set(.monad_state_node_state_self_stake_bps, 1 << 16);
    const node = buildNode(&response);
    try std.testing.expectEqual(.validator, node.role);
    try std.testing.expectEqual(null, node.stake_percent);
}

test "Node.fromMetrics when the metrics are random" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    for (0..10_000) |_| {
        const response: metrics.Response = .{
            .metrics = buildMetricsRandom(random),
            .chain_name = null,
            .service_version = null,
        };
        const uptime_us = response.metrics.get(.monad_total_uptime_us).?;
        const node = Node.fromMetrics(&response, .{
            .block_change_uptime_us = if (random.boolean())
                random.uintAtMost(u64, uptime_us)
            else
                null,
            .vote_count_missed = null,
            .vote_count_missed_increase = null,
        });
        if (node.role != .validator) {
            try std.testing.expectEqual(null, node.lead_percent);
            try std.testing.expectEqual(null, node.stake_percent);
        }
        if (node.role != .full_node) try std.testing.expectEqual(null, node.block_source_count);
        if (node.status != .statesync) {
            try std.testing.expectEqual(null, node.statesync_block_count_remaining);
        }
    }
}

test "calculatePacketCountLostDataplane" {
    const count_max = std.math.maxInt(u64);
    const cases = [_]struct {
        udp_error_count_send: ?u64,
        udp_drop_count_egress: ?u64,
        packet_count_lost: ?u64,
    }{
        .{ .udp_error_count_send = 4, .udp_drop_count_egress = 8, .packet_count_lost = 12 },
        .{ .udp_error_count_send = null, .udp_drop_count_egress = 8, .packet_count_lost = null },
        .{ .udp_error_count_send = 4, .udp_drop_count_egress = null, .packet_count_lost = null },
        .{
            .udp_error_count_send = count_max - 1,
            .udp_drop_count_egress = 1,
            .packet_count_lost = count_max,
        },
        .{
            .udp_error_count_send = count_max,
            .udp_drop_count_egress = 1,
            .packet_count_lost = null,
        },
    };
    for (cases) |case| {
        const response = metrics.buildResponse(&.{
            .{
                .metric = .monad_dataplane_udp_total_send_errors,
                .value = case.udp_error_count_send,
            },
            .{
                .metric = .monad_dataplane_udp_total_egress_messages_dropped,
                .value = case.udp_drop_count_egress,
            },
        });

        const packet_count_lost = calculatePacketCountLostDataplane(&response.metrics);
        try std.testing.expectEqual(case.packet_count_lost, packet_count_lost);
    }
}
