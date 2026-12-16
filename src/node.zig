//! This turns the node's metrics response into `Node`.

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

/// This holds the node's values, `null` when unknown, too big for its type, or for the other role.
/// Each `_count` with an `_increase` is a total since the node started.
/// Each `_increase` is its count's growth in this session, summed across resets.
pub const Node = struct {
    role: ?Role,
    status: ?Status,
    chain: ?metrics.Chain,
    version: ?metrics.Version,
    uptime_us: u64,
    block_number: ?u64,
    block_age_ms: ?u64,
    block_time_ms: ?u64,
    transactions_per_second: ?u64,
    statesync_block_count_remaining: ?u64,
    execution_lagging_count: ?u64,
    execution_lagging_count_increase: ?u64,
    bad_state_root_count: ?u64,
    bad_state_root_count_increase: ?u64,
    round_percent_vote: ?u64,
    round_percent_timeout: ?u64,
    round_percent_leader: ?u64,
    round_timeout_count: ?u64,
    round_timeout_count_increase: ?u64,
    local_timeout_count: ?u64,
    local_timeout_count_increase: ?u64,
    vote_count_missed: ?u64,
    vote_count_missed_increase: ?u64,
    vote_delay_ms_p50: ?u64,
    vote_delay_ms_p90: ?u64,
    vote_delay_ms_p99: ?u64,
    stake_percent: ?u16,
    txpool_transaction_count: ?u64,
    txpool_drop_count_pool_full: ?u64,
    txpool_drop_count_pool_full_increase: ?u64,
    peer_count: ?u32,
    validator_count_upstream: ?u32,
    full_node_count_downstream: ?u32,
    raptorcast_group_count: ?u32,
    broadcast_latency_ms_p99: ?u64,
    udp_error_count_receive: ?u64,
    udp_error_count_receive_increase: ?u64,
    udp_error_count_send: ?u64,
    udp_error_count_send_increase: ?u64,
    udp_drop_count_egress: ?u64,
    udp_drop_count_egress_increase: ?u64,

    const Role = enum { full_node, validator };
    const Status = enum { starting, statesync, live };

    comptime {
        assert(@sizeOf(Node) == 560);
    }

    /// This compares the response with older ones for rates.
    pub fn fromMetrics(response: *const metrics.Response, options: struct {
        increase: *const Metrics,
        window_start: ?*const Metrics,
        block_change_uptime_us: ?u64,
        vote_count_missed: ?u64,
        vote_count_missed_increase: ?u64,
    }) Node {
        const now = &response.metrics;
        // A response from `metrics.parse` always has an uptime.
        const uptime_us = now.get(.monad_total_uptime_us).?;
        const role = chooseRole(now);
        const status = chooseStatus(now);
        const window: Window = .{ .start = options.window_start, .end = now };
        // An increase shows only beside its count.
        const increase: Metrics = .{
            .values = options.increase.values,
            .present = options.increase.present.intersectWith(now.present),
        };
        // The missed votes show only while the response has their counters.
        const vote_count_missed = if (calculateVoteCountMissed(now) == null)
            null
        else
            options.vote_count_missed;
        // Basis points are already hundredths of a percent, so `stake_percent` needs no scaling.
        comptime assert(constants.percent_scale == 2);
        var node: Node = .{
            .role = role,
            .status = status,
            .chain = response.chain,
            .version = response.service_version,
            .uptime_us = uptime_us,
            .block_number = now.get(.monad_execution_ledger_block_num),
            .block_age_ms = calculateBlockAgeMs(.{
                .uptime_us = uptime_us,
                .block_change_uptime_us = options.block_change_uptime_us,
            }),
            .block_time_ms = calculateBlockTimeMs(window),
            .transactions_per_second = calculateTransactionsPerSecond(window),
            .statesync_block_count_remaining = calculateStatesyncBlockCountRemaining(now, status),
            .execution_lagging_count = now.get(.monad_state_consensus_events_rx_execution_lagging),
            .execution_lagging_count_increase = increase.get(
                .monad_state_consensus_events_rx_execution_lagging,
            ),
            .bad_state_root_count = now.get(.monad_state_consensus_events_rx_bad_state_root),
            .bad_state_root_count_increase = increase.get(
                .monad_state_consensus_events_rx_bad_state_root,
            ),
            .round_percent_vote = calculateRoundPercent(
                now,
                .monad_state_consensus_events_created_vote,
            ),
            .round_percent_timeout = calculateRoundPercent(
                now,
                .monad_state_consensus_events_enter_new_round_tc,
            ),
            .round_percent_leader = calculateRoundPercent(
                now,
                .monad_state_consensus_events_creating_proposal,
            ),
            .round_timeout_count = now.get(.monad_state_consensus_events_enter_new_round_tc),
            .round_timeout_count_increase = increase.get(
                .monad_state_consensus_events_enter_new_round_tc,
            ),
            .local_timeout_count = now.get(.monad_state_consensus_events_local_timeout),
            .local_timeout_count_increase = increase.get(
                .monad_state_consensus_events_local_timeout,
            ),
            .vote_count_missed = vote_count_missed,
            .vote_count_missed_increase = if (vote_count_missed == null)
                null
            else
                options.vote_count_missed_increase,
            .vote_delay_ms_p50 = getVoteDelayMs(
                now,
                .monad_state_vote_delay_ready_after_timer_start_p50_ms,
            ),
            .vote_delay_ms_p90 = getVoteDelayMs(
                now,
                .monad_state_vote_delay_ready_after_timer_start_p90_ms,
            ),
            .vote_delay_ms_p99 = getVoteDelayMs(
                now,
                .monad_state_vote_delay_ready_after_timer_start_p99_ms,
            ),
            .stake_percent = narrow(u16, now.get(.monad_state_node_state_self_stake_bps)),
            .txpool_transaction_count = now.get(.monad_bft_txpool_pool_tracked_txs),
            .txpool_drop_count_pool_full = now.get(.monad_bft_txpool_pool_drop_pool_full),
            .txpool_drop_count_pool_full_increase = increase.get(
                .monad_bft_txpool_pool_drop_pool_full,
            ),
            .peer_count = getCount(now, .monad_peer_disc_num_peers),
            .validator_count_upstream = getCount(now, .monad_peer_disc_num_upstream_validators),
            .full_node_count_downstream = getCount(now, .monad_peer_disc_num_downstream_fullnodes),
            .raptorcast_group_count = getCount(
                now,
                .monad_bft_raptorcast_secondary_client_num_current_groups,
            ),
            .broadcast_latency_ms_p99 = getBroadcastLatencyMs(now, role),
            .udp_error_count_receive = now.get(.monad_dataplane_udp_total_receive_errors),
            .udp_error_count_receive_increase = increase.get(
                .monad_dataplane_udp_total_receive_errors,
            ),
            .udp_error_count_send = now.get(.monad_dataplane_udp_total_send_errors),
            .udp_error_count_send_increase = increase.get(
                .monad_dataplane_udp_total_send_errors,
            ),
            .udp_drop_count_egress = now.get(.monad_dataplane_udp_total_egress_messages_dropped),
            .udp_drop_count_egress_increase = increase.get(
                .monad_dataplane_udp_total_egress_messages_dropped,
            ),
        };
        node.clearOtherRole();
        return node;
    }

    /// This keeps only the fields for the node's role.
    fn clearOtherRole(node: *Node) void {
        if (node.role != .validator) {
            node.round_percent_leader = null;
            node.stake_percent = null;
            node.txpool_transaction_count = null;
            node.txpool_drop_count_pool_full = null;
            node.txpool_drop_count_pool_full_increase = null;
            node.full_node_count_downstream = null;
        }
        if (node.role != .full_node) {
            node.validator_count_upstream = null;
            node.raptorcast_group_count = null;
        }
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

/// This pairs older metrics with the newest, to see how much each metric grew.
const Window = struct {
    start: ?*const Metrics,
    end: *const Metrics,

    /// This returns `null` when either end is unknown or the metric went down.
    fn calculateGrowth(window: Window, metric: Metric) ?u64 {
        const window_start = window.start orelse return null;
        const start = window_start.get(metric) orelse return null;
        const end = window.end.get(metric) orelse return null;
        return std.math.sub(u64, end, start) catch null;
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

/// This returns the metric's share of all rounds since the node started.
fn calculateRoundPercent(now: *const Metrics, metric: Metric) ?u64 {
    const part = now.get(metric) orelse return null;
    const qc_count = now.get(.monad_state_consensus_events_enter_new_round_qc) orelse return null;
    const tc_count = now.get(.monad_state_consensus_events_enter_new_round_tc) orelse return null;
    // Monad does not count the node's first round (`monad-consensus/src/pacemaker.rs`).
    const round_count = @as(u128, qc_count) + tc_count + 1;
    if (part > round_count) return null;
    const percent = @as(u128, part) * constants.hundred_percent / round_count;
    assert(percent <= constants.hundred_percent);
    return @intCast(percent);
}

/// This returns the rounds the node entered and did not vote in.
pub fn calculateVoteCountMissed(now: *const Metrics) ?u64 {
    const qc_count = now.get(.monad_state_consensus_events_enter_new_round_qc) orelse return null;
    const tc_count = now.get(.monad_state_consensus_events_enter_new_round_tc) orelse return null;
    const vote_count = now.get(.monad_state_consensus_events_created_vote) orelse return null;
    // A node that syncs has entered no round (`monad-state/src/lib.rs`).
    if (qc_count == 0 and tc_count == 0) return 0;
    // Monad does not count the node's first round (`monad-consensus/src/pacemaker.rs`).
    const round_count = @as(u128, qc_count) + tc_count + 1;
    // Counters read one by one can show a vote before its round.
    return std.math.cast(u64, round_count -| vote_count);
}

/// Receive errors are left out, as Monad counts a retry as one (`monad-dataplane/src/udp.rs`).
pub fn calculatePacketCountLostDataplane(counts: *const Metrics) ?u64 {
    return stdx.calculateSum(&.{
        counts.get(.monad_dataplane_udp_total_send_errors),
        counts.get(.monad_dataplane_udp_total_egress_messages_dropped),
    });
}

fn getVoteDelayMs(now: *const Metrics, metric: Metric) ?u64 {
    // Monad reports 0 with no recent samples (`monad-consensus-state/src/vote_delay_metrics.rs`).
    const delay_ms = now.get(metric) orelse return null;
    return if (delay_ms == 0) null else delay_ms;
}

fn getBroadcastLatencyMs(now: *const Metrics, role: ?Node.Role) ?u64 {
    const count_metric: Metric, const p99_metric: Metric = switch (role orelse return null) {
        .validator => .{
            .monad_bft_raptorcast_udp_primary_broadcast_latency_count,
            .monad_bft_raptorcast_udp_primary_broadcast_latency_p99_ms,
        },
        .full_node => .{
            .monad_bft_raptorcast_udp_secondary_broadcast_latency_count,
            .monad_bft_raptorcast_udp_secondary_broadcast_latency_p99_ms,
        },
    };
    // The p99 reads 0 until the first sample (`monad-raptorcast/src/metrics.rs`).
    const sample_count = now.get(count_metric) orelse return null;
    if (sample_count == 0) return null;
    return now.get(p99_metric);
}

/// This returns `null` when a count does not fit the `u32` that `docs/style.md` asks for.
fn getCount(now: *const Metrics, metric: Metric) ?u32 {
    return narrow(u32, now.get(metric));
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
    .{ .metric = .monad_state_consensus_events_rx_execution_lagging, .value = 1451 },
    .{ .metric = .monad_state_consensus_events_rx_bad_state_root, .value = 0 },
    .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = 1362166 },
    .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 1768 },
    .{ .metric = .monad_state_consensus_events_created_vote, .value = 1358949 },
    .{ .metric = .monad_state_consensus_events_creating_proposal, .value = 0 },
    .{ .metric = .monad_state_consensus_events_local_timeout, .value = 2033 },
    .{ .metric = .monad_state_vote_delay_ready_after_timer_start_p50_ms, .value = 76 },
    .{ .metric = .monad_state_vote_delay_ready_after_timer_start_p90_ms, .value = 190 },
    .{ .metric = .monad_state_vote_delay_ready_after_timer_start_p99_ms, .value = 295 },
    .{ .metric = .monad_state_node_state_self_stake_bps, .value = 0 },
    .{ .metric = .monad_bft_txpool_pool_tracked_txs, .value = 0 },
    .{ .metric = .monad_bft_txpool_pool_drop_pool_full, .value = 0 },
    .{ .metric = .monad_peer_disc_num_peers, .value = 226 },
    .{ .metric = .monad_peer_disc_num_upstream_validators, .value = 3 },
    .{ .metric = .monad_peer_disc_num_downstream_fullnodes, .value = 0 },
    .{ .metric = .monad_bft_raptorcast_secondary_client_num_current_groups, .value = 3 },
    .{ .metric = .monad_bft_raptorcast_udp_primary_broadcast_latency_p99_ms, .value = 0 },
    .{ .metric = .monad_bft_raptorcast_udp_secondary_broadcast_latency_p99_ms, .value = 149 },
    .{ .metric = .monad_bft_raptorcast_udp_primary_broadcast_latency_count, .value = 0 },
    .{ .metric = .monad_bft_raptorcast_udp_secondary_broadcast_latency_count, .value = 234 },
    .{ .metric = .monad_dataplane_udp_total_receive_errors, .value = 0 },
    .{ .metric = .monad_dataplane_udp_total_send_errors, .value = 0 },
    .{ .metric = .monad_dataplane_udp_total_egress_messages_dropped, .value = 0 },
};

fn buildNode(response: *const metrics.Response) Node {
    return .fromMetrics(response, .{
        .increase = &.zeroes,
        .window_start = null,
        .block_change_uptime_us = null,
        .vote_count_missed = null,
        .vote_count_missed_increase = null,
    });
}

test "Node.fromMetrics" {
    const response = metrics.buildResponse(&full_node_values);
    var increase: Metrics = .zeroes;
    increase.values.set(.monad_state_consensus_events_rx_execution_lagging, 3);
    increase.values.set(.monad_state_consensus_events_local_timeout, 5);
    var window_start = response.metrics;
    window_start.values.set(.monad_total_uptime_us, 412328239137 - 3_000_000);
    window_start.values.set(.monad_execution_ledger_num_commits, 1362987 - 10);
    window_start.values.set(.monad_execution_ledger_num_tx_commits, 47171157 - 4000);

    const node = Node.fromMetrics(&response, .{
        .increase = &increase,
        .window_start = &window_start,
        .block_change_uptime_us = 412328239137 - 120_000,
        .vote_count_missed = 7,
        .vote_count_missed_increase = 2,
    });
    try std.testing.expectEqual(Node{
        .role = .full_node,
        .status = .live,
        .chain = .mainnet,
        .version = null,
        .uptime_us = 412328239137,
        .block_number = 126006777,
        .block_age_ms = 120,
        .block_time_ms = 3000,
        .transactions_per_second = 13333,
        .statesync_block_count_remaining = null,
        .execution_lagging_count = 1451,
        .execution_lagging_count_increase = 3,
        .bad_state_root_count = 0,
        .bad_state_root_count_increase = 0,
        .round_percent_vote = 9963,
        .round_percent_timeout = 12,
        .round_percent_leader = null,
        .round_timeout_count = 1768,
        .round_timeout_count_increase = 0,
        .local_timeout_count = 2033,
        .local_timeout_count_increase = 5,
        .vote_count_missed = 7,
        .vote_count_missed_increase = 2,
        .vote_delay_ms_p50 = 76,
        .vote_delay_ms_p90 = 190,
        .vote_delay_ms_p99 = 295,
        .stake_percent = null,
        .txpool_transaction_count = null,
        .txpool_drop_count_pool_full = null,
        .txpool_drop_count_pool_full_increase = null,
        .peer_count = 226,
        .validator_count_upstream = 3,
        .full_node_count_downstream = null,
        .raptorcast_group_count = 3,
        .broadcast_latency_ms_p99 = 149,
        .udp_error_count_receive = 0,
        .udp_error_count_receive_increase = 0,
        .udp_error_count_send = 0,
        .udp_error_count_send_increase = 0,
        .udp_drop_count_egress = 0,
        .udp_drop_count_egress_increase = 0,
    }, node);
}

test "Node.fromMetrics when the node is a validator" {
    const response = metrics.buildResponse(&.{
        .{ .metric = .monad_statesync_syncing, .value = 0 },
        .{ .metric = .monad_state_node_state_self_stake_bps, .value = 120 },
        .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = 89 },
        .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 10 },
        .{ .metric = .monad_state_consensus_events_created_vote, .value = 95 },
        .{ .metric = .monad_state_consensus_events_creating_proposal, .value = 5 },
        .{ .metric = .monad_bft_txpool_pool_tracked_txs, .value = 10 },
        .{ .metric = .monad_bft_txpool_pool_drop_pool_full, .value = 2 },
        .{ .metric = .monad_peer_disc_num_upstream_validators, .value = 3 },
        .{ .metric = .monad_peer_disc_num_downstream_fullnodes, .value = 5 },
        .{ .metric = .monad_bft_raptorcast_secondary_client_num_current_groups, .value = 4 },
        .{ .metric = .monad_bft_raptorcast_udp_primary_broadcast_latency_count, .value = 3 },
        .{ .metric = .monad_bft_raptorcast_udp_primary_broadcast_latency_p99_ms, .value = 40 },
    });
    const node = buildNode(&response);
    try std.testing.expectEqual(.validator, node.role);
    try std.testing.expectEqual(9500, node.round_percent_vote);
    try std.testing.expectEqual(1000, node.round_percent_timeout);
    try std.testing.expectEqual(500, node.round_percent_leader);
    try std.testing.expectEqual(120, node.stake_percent);
    try std.testing.expectEqual(10, node.txpool_transaction_count);
    try std.testing.expectEqual(2, node.txpool_drop_count_pool_full);
    try std.testing.expectEqual(0, node.txpool_drop_count_pool_full_increase);
    try std.testing.expectEqual(5, node.full_node_count_downstream);
    try std.testing.expectEqual(null, node.validator_count_upstream);
    try std.testing.expectEqual(null, node.raptorcast_group_count);
    try std.testing.expectEqual(40, node.broadcast_latency_ms_p99);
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

test "Node.fromMetrics when an increase is unknown" {
    var response = metrics.buildResponse(&full_node_values);
    response.metrics.present.remove(.monad_state_consensus_events_rx_execution_lagging);
    var increase: Metrics = .zeroes;
    increase.present.remove(.monad_state_consensus_events_local_timeout);
    const node = Node.fromMetrics(&response, .{
        .increase = &increase,
        .window_start = null,
        .block_change_uptime_us = null,
        .vote_count_missed = null,
        .vote_count_missed_increase = null,
    });
    try std.testing.expectEqual(null, node.execution_lagging_count);
    try std.testing.expectEqual(null, node.execution_lagging_count_increase);
    try std.testing.expectEqual(2033, node.local_timeout_count);
    try std.testing.expectEqual(null, node.local_timeout_count_increase);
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
            .increase = &.zeroes,
            .window_start = null,
            .block_change_uptime_us = null,
            .vote_count_missed = case.vote_count_missed_option,
            .vote_count_missed_increase = 4,
        });
        try std.testing.expectEqual(case.vote_count_missed, node.vote_count_missed);
        try std.testing.expectEqual(case.increase, node.vote_count_missed_increase);
    }
}

test "Node.fromMetrics when the window is missing" {
    const response = metrics.buildResponse(&full_node_values);
    const node = buildNode(&response);
    try std.testing.expectEqual(null, node.block_time_ms);
    try std.testing.expectEqual(null, node.transactions_per_second);
    try std.testing.expectEqual(null, node.block_age_ms);
    try std.testing.expectEqual(126006777, node.block_number);
}

test "Node.fromMetrics when no time has passed" {
    const response = metrics.buildResponse(&full_node_values);
    var window_start = response.metrics;
    window_start.values.set(.monad_execution_ledger_num_commits, 1362987 - 10);
    const node = Node.fromMetrics(&response, .{
        .increase = &.zeroes,
        .window_start = &window_start,
        .block_change_uptime_us = 412328239137,
        .vote_count_missed = null,
        .vote_count_missed_increase = null,
    });
    try std.testing.expectEqual(null, node.block_time_ms);
    try std.testing.expectEqual(null, node.transactions_per_second);
    try std.testing.expectEqual(0, node.block_age_ms);
}

test "Node.fromMetrics when no block was committed" {
    const response = metrics.buildResponse(&full_node_values);
    var window_start = response.metrics;
    window_start.values.set(.monad_total_uptime_us, 412328239137 - 3_000_000);
    const node = Node.fromMetrics(&response, .{
        .increase = &.zeroes,
        .window_start = &window_start,
        .block_change_uptime_us = null,
        .vote_count_missed = null,
        .vote_count_missed_increase = null,
    });
    try std.testing.expectEqual(null, node.block_time_ms);
    try std.testing.expectEqual(0, node.transactions_per_second);
}

test "Node.fromMetrics when the node has just started" {
    const response = metrics.buildResponse(&.{
        .{ .metric = .monad_statesync_syncing, .value = 1 },
        .{ .metric = .monad_statesync_last_target, .value = 0 },
        .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = 0 },
        .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 0 },
        .{ .metric = .monad_state_consensus_events_created_vote, .value = 1 },
        .{ .metric = .monad_state_vote_delay_ready_after_timer_start_p50_ms, .value = 0 },
    });
    const node = buildNode(&response);
    try std.testing.expectEqual(.starting, node.status);
    try std.testing.expectEqual(null, node.role);
    try std.testing.expectEqual(10000, node.round_percent_vote);
    try std.testing.expectEqual(0, node.round_percent_timeout);
    try std.testing.expectEqual(null, node.vote_delay_ms_p50);
}

test "Node.fromMetrics when there are more votes than rounds" {
    const response = metrics.buildResponse(&.{
        .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = 0 },
        .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = 0 },
        .{ .metric = .monad_state_consensus_events_created_vote, .value = 2 },
    });
    try std.testing.expectEqual(null, buildNode(&response).round_percent_vote);
}

test "Node.fromMetrics when the broadcast has no samples" {
    var response = metrics.buildResponse(&full_node_values);
    response.metrics.values.set(.monad_bft_raptorcast_udp_secondary_broadcast_latency_count, 0);
    const node = buildNode(&response);
    try std.testing.expectEqual(.full_node, node.role);
    try std.testing.expectEqual(null, node.broadcast_latency_ms_p99);
}

test "Node.fromMetrics when a value is too big" {
    var response = metrics.buildResponse(&full_node_values);
    response.metrics.values.set(.monad_peer_disc_num_peers, std.math.maxInt(u32));
    response.metrics.values.set(.monad_state_node_state_self_stake_bps, std.math.maxInt(u16));
    const count_max = std.math.maxInt(u64);
    response.metrics.values.set(.monad_state_consensus_events_enter_new_round_qc, count_max);
    response.metrics.values.set(.monad_state_consensus_events_enter_new_round_tc, count_max);
    const node_max = buildNode(&response);
    try std.testing.expectEqual(std.math.maxInt(u32), node_max.peer_count);
    try std.testing.expectEqual(std.math.maxInt(u16), node_max.stake_percent);
    try std.testing.expectEqual(4999, node_max.round_percent_timeout);

    response.metrics.values.set(.monad_peer_disc_num_peers, 1 << 32);
    response.metrics.values.set(.monad_state_node_state_self_stake_bps, 1 << 16);
    const node = buildNode(&response);
    try std.testing.expectEqual(null, node.peer_count);
    try std.testing.expectEqual(.validator, node.role);
    try std.testing.expectEqual(null, node.stake_percent);
}

test "Node.fromMetrics when the metrics are random" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    for (0..10_000) |_| {
        var all: [3]Metrics = undefined;
        for (&all) |*result| {
            result.* = .empty;
            for (std.enums.values(Metric)) |metric| {
                if (random.boolean()) continue;
                const value = if (random.boolean()) random.uintAtMost(u64, 3) else random.int(u64);
                result.set(metric, value);
            }
        }
        all[0].present.insert(.monad_total_uptime_us);
        const response: metrics.Response = .{
            .metrics = all[0],
            .chain = null,
            .service_version = null,
        };
        const node = Node.fromMetrics(&response, .{
            .increase = &all[1],
            .window_start = if (random.boolean()) &all[2] else null,
            .block_change_uptime_us = if (random.boolean())
                random.uintAtMost(u64, all[0].get(.monad_total_uptime_us).?)
            else
                null,
            .vote_count_missed = null,
            .vote_count_missed_increase = null,
        });
        if (node.role != .validator) {
            try std.testing.expectEqual(null, node.round_percent_leader);
            try std.testing.expectEqual(null, node.stake_percent);
            try std.testing.expectEqual(null, node.txpool_transaction_count);
            try std.testing.expectEqual(null, node.full_node_count_downstream);
            try std.testing.expectEqual(null, node.txpool_drop_count_pool_full);
            try std.testing.expectEqual(null, node.txpool_drop_count_pool_full_increase);
        }
        if (node.role != .full_node) {
            try std.testing.expectEqual(null, node.validator_count_upstream);
            try std.testing.expectEqual(null, node.raptorcast_group_count);
        }
        if (node.status != .statesync) {
            try std.testing.expectEqual(null, node.statesync_block_count_remaining);
        }
        if (node.role == null) try std.testing.expectEqual(null, node.broadcast_latency_ms_p99);
    }
}

test "calculateVoteCountMissed" {
    const count_max = std.math.maxInt(u64);
    const cases = [_]struct {
        qc_count: ?u64,
        tc_count: ?u64,
        vote_count: ?u64,
        vote_count_missed: ?u64,
    }{
        .{ .qc_count = 10, .tc_count = 2, .vote_count = 12, .vote_count_missed = 1 },
        .{ .qc_count = 10, .tc_count = 2, .vote_count = 13, .vote_count_missed = 0 },
        .{ .qc_count = 10, .tc_count = 2, .vote_count = 14, .vote_count_missed = 0 },
        .{ .qc_count = 0, .tc_count = 0, .vote_count = 0, .vote_count_missed = 0 },
        .{ .qc_count = 0, .tc_count = 0, .vote_count = 1, .vote_count_missed = 0 },
        .{ .qc_count = 1, .tc_count = 0, .vote_count = 0, .vote_count_missed = 2 },
        .{ .qc_count = 0, .tc_count = 1, .vote_count = 0, .vote_count_missed = 2 },
        .{
            .qc_count = count_max - 1,
            .tc_count = 0,
            .vote_count = 0,
            .vote_count_missed = count_max,
        },
        .{ .qc_count = count_max, .tc_count = 0, .vote_count = 0, .vote_count_missed = null },
        .{
            .qc_count = count_max,
            .tc_count = 0,
            .vote_count = 1,
            .vote_count_missed = count_max,
        },
        .{ .qc_count = null, .tc_count = 2, .vote_count = 12, .vote_count_missed = null },
        .{ .qc_count = 10, .tc_count = null, .vote_count = 12, .vote_count_missed = null },
        .{ .qc_count = 10, .tc_count = 2, .vote_count = null, .vote_count_missed = null },
    };
    for (cases) |case| {
        const response = metrics.buildResponse(&.{
            .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = case.qc_count },
            .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = case.tc_count },
            .{ .metric = .monad_state_consensus_events_created_vote, .value = case.vote_count },
        });
        const vote_count_missed = calculateVoteCountMissed(&response.metrics);
        try std.testing.expectEqual(case.vote_count_missed, vote_count_missed);
    }
    const response = metrics.buildResponse(&full_node_values);
    const vote_count_missed = calculateVoteCountMissed(&response.metrics);
    try std.testing.expectEqual(1362166 + 1768 + 1 - 1358949, vote_count_missed);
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
            .{ .metric = .monad_dataplane_udp_total_receive_errors, .value = 16 },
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
