//! This parses the metrics response of monad-bft.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const stdx = @import("stdx.zig");

const response_size_max = constants.response_size_max;

/// This keeps every value exact as a JSON number.
const metric_digit_count_max = 15;

comptime {
    assert(std.math.pow(u64, 10, metric_digit_count_max) <= 1 << 53);
}

const status_line_start = "HTTP/1.1 200 ";
const header_end = "\r\n\r\n";

/// These are the exact `/metrics` names of monad-bft.
pub const Metric = enum {
    monad_total_uptime_us,
    monad_execution_ledger_block_num,
    monad_execution_ledger_num_commits,
    monad_execution_ledger_num_tx_commits,
    monad_statesync_syncing,
    monad_statesync_last_target,
    monad_statesync_progress_estimate,
    monad_state_consensus_events_enter_new_round_qc,
    monad_state_consensus_events_enter_new_round_tc,
    monad_state_consensus_events_created_vote,
    monad_state_consensus_events_creating_proposal,
    monad_state_node_state_self_stake_bps,
    monad_peer_disc_num_peers,
    monad_bft_raptorcast_secondary_client_num_current_groups,
    monad_dataplane_udp_total_send_errors,
    monad_dataplane_udp_total_egress_messages_dropped,
    monad_triedb_disk_capacity_bytes,
    monad_triedb_disk_used_bytes,

    /// monad-bft only raises a counter from 0 with `inc` or `add`, so its growth can be summed.
    fn isCounter(metric: Metric) bool {
        return switch (metric) {
            .monad_execution_ledger_num_commits,
            .monad_execution_ledger_num_tx_commits,
            .monad_state_consensus_events_enter_new_round_qc,
            .monad_state_consensus_events_enter_new_round_tc,
            .monad_state_consensus_events_created_vote,
            .monad_state_consensus_events_creating_proposal,
            .monad_dataplane_udp_total_send_errors,
            .monad_dataplane_udp_total_egress_messages_dropped,
            => true,
            .monad_total_uptime_us,
            .monad_execution_ledger_block_num,
            .monad_statesync_syncing,
            .monad_statesync_last_target,
            .monad_statesync_progress_estimate,
            .monad_state_node_state_self_stake_bps,
            .monad_peer_disc_num_peers,
            .monad_bft_raptorcast_secondary_client_num_current_groups,
            .monad_triedb_disk_capacity_bytes,
            .monad_triedb_disk_used_bytes,
            => false,
        };
    }
};

pub const counters: std.enums.EnumSet(Metric) = counters: {
    var set: std.enums.EnumSet(Metric) = .empty;
    for (std.enums.values(Metric)) |metric| set.setPresent(metric, metric.isCounter());
    break :counters set;
};

pub const Metrics = struct {
    values: std.enums.EnumArray(Metric, u64),
    present: std.enums.EnumSet(Metric),

    comptime {
        assert(@sizeOf(Metrics) == 152);
    }

    /// This has no metric.
    pub const empty: Metrics = .{ .values = .initFill(0), .present = .empty };

    /// This has every metric at 0.
    pub const zeroes: Metrics = .{ .values = .initFill(0), .present = .full };

    /// This is `null` when the metric is missing, repeated, or bad.
    pub fn get(metrics: *const Metrics, metric: Metric) ?u64 {
        return if (metrics.present.contains(metric)) metrics.values.get(metric) else null;
    }

    pub fn set(metrics: *Metrics, metric: Metric, value: u64) void {
        metrics.values.set(metric, value);
        metrics.present.insert(metric);
    }

    /// This returns the rounds the node entered and did not vote in.
    pub fn calculateVoteCountMissed(metrics: *const Metrics) ?u64 {
        const qc_count = metrics.get(.monad_state_consensus_events_enter_new_round_qc) orelse
            return null;
        const tc_count = metrics.get(.monad_state_consensus_events_enter_new_round_tc) orelse
            return null;
        const vote_count = metrics.get(.monad_state_consensus_events_created_vote) orelse
            return null;
        // A node that syncs has entered no round (`monad-state/src/lib.rs`).
        if (qc_count == 0 and tc_count == 0) return 0;
        // Monad does not count the node's first round (`monad-consensus/src/pacemaker.rs`).
        const round_count = @as(u128, qc_count) + tc_count + 1;
        // Counters read one by one can show a vote before its round.
        return std.math.cast(u64, round_count -| vote_count);
    }
};

test "Metrics.get" {
    var metrics: Metrics = .{ .values = .initFill(7), .present = .empty };
    try std.testing.expectEqual(null, metrics.get(.monad_total_uptime_us));
    metrics.present.insert(.monad_total_uptime_us);
    try std.testing.expectEqual(7, metrics.get(.monad_total_uptime_us));
}

test "Metrics.set" {
    var metrics: Metrics = .empty;
    metrics.set(.monad_total_uptime_us, 7);
    try std.testing.expectEqual(7, metrics.get(.monad_total_uptime_us));
    try std.testing.expectEqual(1, metrics.present.count());
}

test "Metrics.calculateVoteCountMissed" {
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
        .{
            .qc_count = 1362166,
            .tc_count = 1768,
            .vote_count = 1358949,
            .vote_count_missed = 1362166 + 1768 + 1 - 1358949,
        },
    };
    for (cases) |case| {
        const metrics = buildResponse(&.{
            .{ .metric = .monad_state_consensus_events_enter_new_round_qc, .value = case.qc_count },
            .{ .metric = .monad_state_consensus_events_enter_new_round_tc, .value = case.tc_count },
            .{ .metric = .monad_state_consensus_events_created_vote, .value = case.vote_count },
        }).metrics;
        const vote_count_missed = metrics.calculateVoteCountMissed();
        try std.testing.expectEqual(case.vote_count_missed, vote_count_missed);
    }
}

/// This is the `network` label, set from `network_name` in `monad-node/src/main.rs`.
pub const ChainName = enum { mainnet, testnet };

/// This is the start of a version string, like `0.16.5`.
pub const Version = struct {
    major: u16,
    minor: u16,
    patch: u16,

    pub fn parse(text: []const u8) ?Version {
        const major, const after_major = std.mem.cutScalar(u8, text, '.') orelse return null;
        const minor, const after_minor = std.mem.cutScalar(u8, after_major, '.') orelse return null;
        const patch_end = std.mem.findNone(u8, after_minor, "0123456789") orelse after_minor.len;
        return .{
            .major = parseNumber(major) orelse return null,
            .minor = parseNumber(minor) orelse return null,
            .patch = parseNumber(after_minor[0..patch_end]) orelse return null,
        };
    }

    fn parseNumber(text: []const u8) ?u16 {
        return std.math.cast(u16, stdx.parseDecimal(text) orelse return null);
    }
};

/// This is copied, so nothing points into the read buffer.
pub const Response = struct {
    metrics: Metrics,
    chain_name: ?ChainName,
    service_version: ?Version,

    comptime {
        assert(@sizeOf(Response) == 168);
    }
};

const ParseResult = union(enum) {
    incomplete,
    complete: Response,
    invalid: InvalidReason,
};

const InvalidReason = enum {
    /// This is a bad status line or content length.
    header,
    response_size,
    /// This is a body without a final newline.
    line_end,
    /// This is a missing or bad uptime, which every rate needs.
    uptime,
};

/// This reads the bytes received so far, up to the end of the body.
pub fn parse(text: []const u8) ParseResult {
    assert(text.len <= response_size_max);

    // Text still arriving is checked only as far as it goes.
    const status_text = text[0..@min(text.len, status_line_start.len)];
    if (!std.mem.startsWith(u8, status_line_start, status_text)) return .{ .invalid = .header };

    const header_end_index = std.mem.find(u8, text, header_end) orelse {
        if (text.len == response_size_max) return .{ .invalid = .response_size };
        return .incomplete;
    };
    const header_size = header_end_index + header_end.len;
    assert(header_size <= text.len);

    const content_length = parseHeader(text[0..header_size]) orelse return .{ .invalid = .header };
    // The claimed length can be any `u64`, so adding it could overflow.
    if (content_length > response_size_max - header_size) return .{ .invalid = .response_size };
    const response_size = header_size + content_length;
    assert(response_size <= response_size_max);
    if (text.len < response_size) return .incomplete;

    const body = text[header_size..response_size];
    if (!std.mem.endsWith(u8, body, "\n")) return .{ .invalid = .line_end };

    var metrics: Metrics = .empty;
    var metrics_seen: std.enums.EnumSet(Metric) = .empty;
    var uptime_labels: []const u8 = "";
    var lines = body;
    while (std.mem.cutScalar(u8, lines, '\n')) |cut| {
        const line, lines = cut;
        const metric_line = parseLine(line) orelse continue;
        const metric = metric_line.metric;
        const is_first = !metrics_seen.contains(metric);
        metrics_seen.insert(metric);
        metrics.present.setPresent(metric, is_first and metric_line.value != null);
        if (metric_line.value) |value| metrics.values.set(metric, value);
        if (metric == .monad_total_uptime_us) uptime_labels = metric_line.labels;
    }
    if (!metrics.present.contains(.monad_total_uptime_us)) return .{ .invalid = .uptime };

    const chain_text = parseLabel(.{ .labels = uptime_labels, .name = "network" }) orelse "";
    const service_version_text =
        parseLabel(.{ .labels = uptime_labels, .name = "service_version" }) orelse "";
    return .{ .complete = .{
        .metrics = metrics,
        .chain_name = std.meta.stringToEnum(ChainName, chain_text),
        .service_version = Version.parse(service_version_text),
    } };
}

fn parseHeader(header: []const u8) ?u64 {
    assert(std.mem.endsWith(u8, header, header_end));

    var content_length: ?u64 = null;
    var lines = std.mem.splitSequence(u8, header[0 .. header.len - header_end.len], "\r\n");
    const status_line = lines.first();
    assert(std.mem.startsWith(u8, status_line, status_line_start));

    while (lines.next()) |line| {
        const name, const value = std.mem.cutScalar(u8, line, ':') orelse continue;
        // HTTP field names ignore case (RFC 9110, section 5.1).
        if (!std.ascii.eqlIgnoreCase(name, "content-length")) continue;
        if (content_length != null) return null;
        // HTTP allows spaces and tabs around a value (RFC 9110, section 5.5).
        content_length = stdx.parseDecimal(std.mem.trim(u8, value, " \t")) orelse return null;
    }
    return content_length;
}

const MetricLine = struct { metric: Metric, value: ?u64, labels: []const u8 };

/// This reads one Prometheus text line, like `name{...} 42`.
fn parseLine(line: []const u8) ?MetricLine {
    // Two SIMD scans find the first brace or space faster than one `findAny` byte loop.
    const space_index = std.mem.findScalar(u8, line, ' ') orelse line.len;
    const name_end = std.mem.findScalar(u8, line[0..space_index], '{') orelse space_index;
    const metric = std.meta.stringToEnum(Metric, line[0..name_end]) orelse return null;
    const rest = line[name_end..];
    const labels_size = if (!std.mem.startsWith(u8, rest, "{"))
        0
    else if (std.mem.findScalarLast(u8, rest, '}')) |index|
        index + 1
    else
        rest.len;
    const value_text = std.mem.cutPrefix(u8, rest[labels_size..], " ") orelse "";
    const is_short = value_text.len <= metric_digit_count_max;
    return .{
        .metric = metric,
        .value = if (is_short) stdx.parseDecimal(value_text) else null,
        .labels = rest[0..labels_size],
    };
}

/// This returns one label's value, as set in `monad-node/src/metrics.rs`.
fn parseLabel(options: struct { labels: []const u8, name: []const u8 }) ?[]const u8 {
    assert(options.name.len > 0);
    assert(std.mem.findAny(u8, options.name, "{,=\"") == null);

    var value: ?[]const u8 = null;
    for (options.labels, 0..) |character, index| {
        if (character != '{' and character != ',') continue;
        const after_name =
            std.mem.cutPrefix(u8, options.labels[index + 1 ..], options.name) orelse continue;
        const after_quote = std.mem.cutPrefix(u8, after_name, "=\"") orelse continue;
        if (value != null) return null;
        const label_value, _ = std.mem.cutScalar(u8, after_quote, '"') orelse return null;
        value = label_value;
    }
    return value;
}

/// This is one metric of a test response, missing when the value is `null`.
pub const MetricValue = struct { metric: Metric, value: ?u64 };

/// This builds a test response from `values`, with the uptime that every response has.
pub fn buildResponse(values: []const MetricValue) Response {
    var metrics: Metrics = .empty;
    metrics.set(.monad_total_uptime_us, 1);
    for (values) |metric_value| {
        metrics.set(metric_value.metric, metric_value.value orelse continue);
    }
    return .{ .metrics = metrics, .chain_name = .mainnet, .service_version = null };
}

/// This builds the text of a test response with a correct content length.
pub fn buildResponseText(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\ncontent-length: {d}\r\n\r\n", .{body.len}) ++
        body;
}

const response_body =
    "monad_total_uptime_us{network=\"mainnet\",service_name=\"node\"," ++
    "service_version=\"0.16.5\"} 412328239137\n" ++
    \\# HELP monad_execution_ledger_block_num Current block number in the execution ledger
    \\# TYPE monad_execution_ledger_block_num gauge
    \\monad_execution_ledger_block_num 126006777
    \\monad_execution_ledger_num_commits 1362987
    \\monad_execution_ledger_num_tx_commits 47171157
    \\monad_statesync_syncing 0
    \\monad_statesync_last_target 0
    \\monad_statesync_progress_estimate 0
    \\monad_state_consensus_events_rx_execution_lagging 1451
    \\monad_state_consensus_events_rx_bad_state_root 0
    \\monad_state_consensus_events_enter_new_round_qc 1362166
    \\monad_state_consensus_events_enter_new_round_tc 1768
    \\monad_state_consensus_events_created_vote 1358949
    \\monad_state_consensus_events_creating_proposal 0
    \\monad_state_consensus_events_local_timeout 2033
    \\monad_state_vote_delay_ready_after_timer_start_p50_ms 76
    \\monad_state_vote_delay_ready_after_timer_start_p90_ms 190
    \\monad_state_vote_delay_ready_after_timer_start_p99_ms 295
    \\monad_state_node_state_self_stake_bps 0
    \\monad_bft_txpool_pool_tracked_txs 0
    \\monad_bft_txpool_pool_drop_pool_full 0
    \\monad_peer_disc_num_peers 226
    \\monad_peer_disc_num_upstream_validators 3
    \\monad_peer_disc_num_downstream_fullnodes 0
    \\monad_bft_raptorcast_secondary_client_num_current_groups 3
    \\monad_bft_raptorcast_secondary_client_received_confirms 17012
    \\monad_bft_raptorcast_udp_primary_broadcast_latency_p99_ms 0
    \\monad_bft_raptorcast_udp_secondary_broadcast_latency_p99_ms 149
    \\monad_bft_raptorcast_udp_primary_broadcast_latency_count 0
    \\monad_bft_raptorcast_udp_secondary_broadcast_latency_count 234
    \\monad_dataplane_udp_total_receive_errors 0
    \\monad_dataplane_udp_total_send_errors 0
    \\monad_dataplane_udp_total_egress_messages_dropped 0
    \\monad_triedb_disk_capacity_bytes 2000397795328
    \\monad_triedb_disk_used_bytes 1365629614592
    \\
    ;

const response = buildResponseText(response_body);

test "parse" {
    const result = parse(response).complete;
    for (std.enums.values(Metric)) |metric| {
        try std.testing.expect(result.metrics.get(metric) != null);
    }
    try std.testing.expectEqual(412328239137, result.metrics.get(.monad_total_uptime_us));
    try std.testing.expectEqual(126006777, result.metrics.get(.monad_execution_ledger_block_num));
    try std.testing.expectEqual(1365629614592, result.metrics.get(.monad_triedb_disk_used_bytes));
    try std.testing.expectEqual(.mainnet, result.chain_name);
    const version: Version = .{ .major = 0, .minor = 16, .patch = 5 };
    try std.testing.expectEqual(version, result.service_version);
    try std.testing.expectEqual(result, parse(response ++ "monad_total_uptime_us 2\n").complete);
}

test "parse when the response is incomplete or invalid" {
    const ok = "HTTP/1.1 200 OK\r\n";
    for ([_][]const u8{
        "",
        "HTTP/1.1 2",
        ok ++ "content-length: 1\r\n",
        ok ++ "Content-Length:\t3 \r\n\r\nab",
        ok ++ "content-length: 262101\r\n\r\n",
    }) |text| {
        try std.testing.expectEqual(ParseResult.incomplete, parse(text));
    }

    const name = "monad_total_uptime_us";
    const cases = [_]struct { text: []const u8, invalid: InvalidReason }{
        .{ .text = "HTTP/1.0 200 OK\r\n", .invalid = .header },
        .{ .text = "HTTP/1.1 404 Not Found\r\n\r\n", .invalid = .header },
        .{ .text = ok ++ "\r\n", .invalid = .header },
        .{ .text = ok ++ "x-content-length: 0\r\n\r\n", .invalid = .header },
        .{ .text = ok ++ "content-length: 0\r\ncontent-length: 0\r\n\r\n", .invalid = .header },
        .{ .text = ok ++ "content-length: 01\r\n\r\n", .invalid = .header },
        .{ .text = ok ++ "content-length: -1\r\n\r\n", .invalid = .header },
        .{ .text = ok ++ "content-length: 262102\r\n\r\n", .invalid = .response_size },
        .{
            .text = ok ++ "content-length: 18446744073709551615\r\n\r\n",
            .invalid = .response_size,
        },
        .{ .text = buildResponseText(name ++ " 1"), .invalid = .line_end },
        .{ .text = buildResponseText(""), .invalid = .line_end },
        .{ .text = buildResponseText("\n"), .invalid = .uptime },
        .{ .text = buildResponseText(name ++ " 1\n" ++ name ++ " 1\n"), .invalid = .uptime },
        .{ .text = buildResponseText(name ++ " 1 1700000000\n"), .invalid = .uptime },
    };
    for (cases) |case| {
        try std.testing.expectEqual(ParseResult{ .invalid = case.invalid }, parse(case.text));
    }
}

test "parse when a value is bad" {
    const name = "monad_execution_ledger_block_num";
    const cases = [_]struct { body: []const u8, value: u64 }{
        .{ .body = name ++ " 7\n", .value = 7 },
        .{ .body = name ++ "{a=\"}\"} 7\n", .value = 7 },
        .{ .body = name ++ " 999999999999999\n", .value = 999999999999999 },
    };
    inline for (cases) |case| {
        const text = "monad_total_uptime_us 1\n" ++ case.body;
        const metrics = parse(buildResponseText(text)).complete.metrics;
        try std.testing.expectEqual(case.value, metrics.get(.monad_execution_ledger_block_num));
    }

    inline for ([_][]const u8{
        name ++ " 1000000000000000\n",
        name ++ " 07\n",
        name ++ "  7\n",
        name ++ "\t7\n",
        name ++ " 7 1700000000\n",
        name ++ "{a=\"b\" 7\n",
        name ++ "\n",
        name ++ " 7\n" ++ name ++ " 7\n",
        name ++ "\n" ++ name ++ " 7\n",
        name ++ " {\n" ++ name ++ " 7\n",
        name ++ "_x 7\n",
        "\n# " ++ name ++ " 7\n",
    }) |body| {
        const text = "monad_total_uptime_us 1\n" ++ body;
        const metrics = parse(buildResponseText(text)).complete.metrics;
        try std.testing.expectEqual(null, metrics.get(.monad_execution_ledger_block_num));
    }
}

test "parse when the labels are unusual" {
    const version: Version = .{ .major = 0, .minor = 16, .patch = 5 };
    const cases = [_]struct {
        labels: []const u8,
        chain_name: ?ChainName,
        service_version: ?Version,
    }{
        .{
            .labels = "{network=\"mainnet\",service_version=\"0.16.5\"}",
            .chain_name = .mainnet,
            .service_version = version,
        },
        .{
            .labels = "{network=\"testnet\"}",
            .chain_name = .testnet,
            .service_version = null,
        },
        .{
            .labels = "{service_version=\"0.16.5-rc1\"}",
            .chain_name = null,
            .service_version = version,
        },
        .{
            .labels = "{service_version=\"65535.0.0\"}",
            .chain_name = null,
            .service_version = .{ .major = 65535, .minor = 0, .patch = 0 },
        },
    };
    inline for (cases) |case| {
        const result = parse(buildResponseText("monad_total_uptime_us" ++ case.labels ++ " 1\n"));
        try std.testing.expectEqual(case.chain_name, result.complete.chain_name);
        try std.testing.expectEqual(case.service_version, result.complete.service_version);
    }

    inline for ([_][]const u8{
        "{network=\"devnet\",service_version=\"1.2\"}",
        "{service_version=\"65536.0.0\"}",
        "{service_version=\"0.016.5\"}",
        "{service_version=\"0.16.\"}",
        "{service_version=\"0.16.x\"}",
        "{network=\"mainnet\",network=\"mainnet\"}",
        "{xnetwork=\"mainnet\"}",
        "{network=\"mainnet}",
        "",
    }) |labels| {
        const result = parse(buildResponseText("monad_total_uptime_us" ++ labels ++ " 1\n"));
        try std.testing.expectEqual(null, result.complete.chain_name);
        try std.testing.expectEqual(null, result.complete.service_version);
    }

    const body = "monad_total_uptime_us 1\n" ++
        "monad_execution_ledger_block_num{network=\"testnet\"} 7\n";
    try std.testing.expectEqual(null, parse(buildResponseText(body)).complete.chain_name);
}

test "parse when the header never ends" {
    var text_buffer: [response_size_max]u8 = undefined;
    @memset(&text_buffer, 'x');
    @memcpy(text_buffer[0..status_line_start.len], status_line_start);
    try std.testing.expectEqual(.incomplete, parse(text_buffer[0 .. response_size_max - 1]));
    try std.testing.expectEqual(ParseResult{ .invalid = .response_size }, parse(&text_buffer));
}

test "parse when the response is cut" {
    for (0..response.len) |size| {
        try std.testing.expectEqual(.incomplete, parse(response[0..size]));
    }
}

test "parse when the response is damaged" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var text_buffer: [response.len]u8 = undefined;
    for (0..10_000) |_| {
        @memcpy(&text_buffer, response);
        for (0..random.intRangeAtMost(u32, 1, 8)) |_| {
            text_buffer[random.uintLessThan(usize, text_buffer.len)] = random.int(u8);
        }
        switch (parse(&text_buffer)) {
            .incomplete, .invalid => {},
            .complete => |complete| {
                try std.testing.expect(complete.metrics.get(.monad_total_uptime_us) != null);
                for (std.enums.values(Metric)) |metric| {
                    const value = complete.metrics.get(metric) orelse continue;
                    try std.testing.expect(value < std.math.pow(u64, 10, metric_digit_count_max));
                }
            },
        }
    }
}
