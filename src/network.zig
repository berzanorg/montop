//! This finds the interface of the default route in `/proc/net/route`.
//! It parses that interface's counters in `/proc/net/dev` and computes the network panel.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const stdx = @import("stdx.zig");

/// This fits the header and 31 routes of `/proc/net/route`.
pub const route_size_max = 32 * route_line_size;

/// This is the longest interface name in bytes.
/// The kernel's `IFNAMSIZ` is 16 because it counts a final zero (`include/uapi/linux/if.h`).
pub const interface_name_size_max = 15;

/// This is the size of each route line, padded with spaces (`net/ipv4/fib_trie.c`).
const route_line_size = 128;

/// This is the field count of a route line (`net/ipv4/fib_trie.c`).
const route_field_count = 11;

/// This route flag (RTF) means the route can be used (`include/uapi/linux/route.h`).
const RTF_UP = 0x0001;

/// This route flag means the route rejects traffic (`include/uapi/linux/route.h`).
const RTF_REJECT = 0x0200;

/// This returns the interface of the default route, like `enp4s0`.
/// The lowest metric wins, then the first route.
/// It is `null` when there is no default route or the text is bad.
/// The name points into `text`.
pub fn parseRoute(text: []const u8) ?[]const u8 {
    assert(text.len <= route_size_max);
    const lines_text = std.mem.cutSuffix(u8, text, "\n") orelse return null;
    var lines = std.mem.splitScalar(u8, lines_text, '\n');
    if (!std.mem.startsWith(u8, lines.first(), "Iface\t")) return null;

    var route_default: ?Route = null;
    while (lines.next()) |line| {
        const route = parseRouteLine(line) orelse return null;
        if (!route.is_default) continue;
        if (route_default) |previous| {
            if (route.metric >= previous.metric) continue;
        }
        route_default = route;
    }
    const route = route_default orelse return null;
    assert(isInterfaceName(route.interface_name));
    return route.interface_name;
}

/// This holds what montop needs from one route line.
const Route = struct { interface_name: []const u8, metric: u32, is_default: bool };

fn parseRouteLine(line: []const u8) ?Route {
    var fields = std.mem.splitScalar(u8, std.mem.trimEnd(u8, line, " "), '\t');
    var field_list: [route_field_count][]const u8 = undefined;
    for (&field_list) |*field| field.* = fields.next() orelse return null;
    if (fields.next() != null) return null;

    const interface_name = field_list[0];
    const destination_text = field_list[1];
    const flags_text = field_list[3];
    const metric_text = field_list[6];
    const mask_text = field_list[7];
    // The kernel writes `*` as the name of a route without an interface (`net/ipv4/fib_trie.c`).
    const has_device = !std.mem.eql(u8, interface_name, "*");
    if (has_device and !isInterfaceName(interface_name)) return null;
    const destination = parseHex(destination_text, 8) orelse return null;
    const flags = parseHex(flags_text, 4) orelse return null;
    const metric = parseMetric(metric_text) orelse return null;
    const mask = parseHex(mask_text, 8) orelse return null;
    return .{
        .interface_name = interface_name,
        .metric = metric,
        .is_default = has_device and destination == 0 and mask == 0 and
            flags & RTF_UP != 0 and flags & RTF_REJECT == 0,
    };
}

/// This checks a name like the kernel's `dev_valid_name` does (`net/core/dev.c`).
/// A name has 1 to 15 bytes, is not `.` or `..`, and has no `/`, `:`, or whitespace.
fn isInterfaceName(text: []const u8) bool {
    if (text.len == 0 or text.len > interface_name_size_max) return false;
    if (std.mem.eql(u8, text, ".") or std.mem.eql(u8, text, "..")) return false;
    for (text) |character| {
        if (character == 0 or character == '/' or character == ':') return false;
        // The kernel also counts the byte 0xA0 as a space (`lib/ctype.c`).
        if (std.ascii.isWhitespace(character) or character == 0xA0) return false;
    }
    return true;
}

/// This reads exactly `digit_count` uppercase hex digits, like `00FFFFFF`.
fn parseHex(text: []const u8, digit_count: u32) ?u32 {
    assert(digit_count <= 8);
    if (text.len != digit_count) return null;
    var value: u32 = 0;
    for (text) |character| {
        if (std.ascii.isLower(character)) return null;
        const digit = std.fmt.charToDigit(character, 16) catch return null;
        value = value << 4 | digit;
    }
    return value;
}

/// This reads the metric, a `u32` that the kernel prints as signed (`net/ipv4/fib_trie.c`).
/// A metric above 2^31 - 1 is written as a negative number.
fn parseMetric(text: []const u8) ?u32 {
    if (std.mem.cutPrefix(u8, text, "-")) |digits| {
        const magnitude = stdx.parseDecimal(digits) orelse return null;
        if (magnitude == 0 or magnitude > 1 << 31) return null;
        // The check above makes this fit a `u32`.
        return @intCast((1 << 32) - magnitude);
    }
    const metric = stdx.parseDecimal(text) orelse return null;
    if (metric > std.math.maxInt(i32)) return null;
    // The check above makes this fit a `u32`.
    return @intCast(metric);
}

/// This holds the counters of one interface, as `/proc/net/dev` shows them.
/// Its `rx_dropped` also counts `rx_missed_errors`.
/// The kernel adds the two in `dev_seq_printf_stats` (`net/core/net-procfs.c`).
pub const LinkStats = struct {
    rx_packets: u64,
    tx_packets: u64,
    rx_bytes: u64,
    tx_bytes: u64,
    rx_errors: u64,
    tx_errors: u64,
    rx_dropped: u64,
    tx_dropped: u64,

    comptime {
        assert(@sizeOf(LinkStats) == 64);
    }

    /// This is `rx_errors` plus `tx_errors`, or `null` on overflow.
    fn countErrors(link_stats: LinkStats) ?u64 {
        return std.math.add(u64, link_stats.rx_errors, link_stats.tx_errors) catch null;
    }

    /// This is `rx_dropped` plus `tx_dropped`, or `null` on overflow.
    fn countDrops(link_stats: LinkStats) ?u64 {
        return std.math.add(u64, link_stats.rx_dropped, link_stats.tx_dropped) catch null;
    }
};

/// This is the number of counters on an interface line of `/proc/net/dev`.
const net_dev_field_count = 16;

/// This returns the counters of one interface from `/proc/net/dev` (`net/core/net-procfs.c`).
/// A line is the name, a colon and 16 numbers: 8 receive counters, then 8 send counters.
/// It is `null` when no whole line has the name, or when its numbers are bad.
/// The first line with the name decides.
/// A last line without a newline is skipped, as the read may have cut it.
pub fn parseNetDev(options: struct { text: []const u8, interface_name: []const u8 }) ?LinkStats {
    assert(isInterfaceName(options.interface_name));
    var rest = options.text;
    while (std.mem.cutScalar(u8, rest, '\n')) |cut| {
        const line, rest = cut;
        // A name has no colon (`dev_valid_name` in `net/core/dev.c`), so the first one ends it.
        const name_text, const numbers_text = std.mem.cutScalar(u8, line, ':') orelse continue;
        const name = std.mem.trimStart(u8, name_text, " ");
        if (!std.mem.eql(u8, name, options.interface_name)) continue;

        var number_list: [net_dev_field_count]u64 = undefined;
        var fields = std.mem.tokenizeScalar(u8, numbers_text, ' ');
        for (&number_list) |*number| {
            number.* = stdx.parseDecimal(fields.next() orelse return null) orelse return null;
        }
        if (fields.next() != null) return null;
        return .{
            .rx_bytes = number_list[0],
            .rx_packets = number_list[1],
            .rx_errors = number_list[2],
            .rx_dropped = number_list[3],
            .tx_bytes = number_list[8],
            .tx_packets = number_list[9],
            .tx_errors = number_list[10],
            .tx_dropped = number_list[11],
        };
    }
    return null;
}

/// This is one reading of the interface counters.
pub const NetworkSample = struct { time_ms: u64, link_stats: ?LinkStats };

/// This holds what the network panel shows, with `null` for an unknown value.
pub const Network = struct {
    receive_bytes_per_second: ?u64,
    send_bytes_per_second: ?u64,
    /// This is `rx_errors` plus `tx_errors`.
    error_count: ?u64,
    /// This is the growth of `error_count` since the baseline.
    error_count_increase: ?u64,
    /// This is `rx_dropped` plus `tx_dropped`.
    drop_count: ?u64,
    /// This is the growth of `drop_count` since the baseline.
    drop_count_increase: ?u64,

    comptime {
        assert(@sizeOf(Network) == 96);
    }

    const unknown: Network = .{
        .receive_bytes_per_second = null,
        .send_bytes_per_second = null,
        .error_count = null,
        .error_count_increase = null,
        .drop_count = null,
        .drop_count_increase = null,
    };

    pub fn fromSamples(samples: []const NetworkSample, options: struct {
        /// This holds the counters at the start, or 0 after a count drops.
        baseline: ?LinkStats,
    }) Network {
        assert(samples.len <= constants.sample_count_max);
        if (samples.len == 0) return unknown;
        for (samples[0 .. samples.len - 1], samples[1..]) |earlier, later| {
            assert(earlier.time_ms <= later.time_ms);
        }
        const link_stats = samples[samples.len - 1].link_stats orelse return unknown;

        const error_count = link_stats.countErrors();
        const drop_count = link_stats.countDrops();
        const error_count_baseline = if (options.baseline) |baseline|
            baseline.countErrors()
        else
            null;
        const drop_count_baseline = if (options.baseline) |baseline|
            baseline.countDrops()
        else
            null;
        return .{
            .receive_bytes_per_second = calculateBytesPerSecond(samples, .rx_bytes),
            .send_bytes_per_second = calculateBytesPerSecond(samples, .tx_bytes),
            .error_count = error_count,
            .error_count_increase = calculateCountIncrease(.{
                .count = error_count,
                .baseline = error_count_baseline,
            }),
            .drop_count = drop_count,
            .drop_count_increase = calculateCountIncrease(.{
                .count = drop_count,
                .baseline = drop_count_baseline,
            }),
        };
    }
};

/// This is one counter value and its time.
const Reading = struct { time_ms: u64, value: u64 };

/// This is the counter's growth per second, from after its last drop to the newest sample.
/// A drop means the counter was reset.
fn calculateBytesPerSecond(
    samples: []const NetworkSample,
    comptime field: std.meta.FieldEnum(LinkStats),
) ?u64 {
    assert(samples.len <= constants.sample_count_max);
    var window_start: ?Reading = null;
    var window_end: ?Reading = null;
    for (samples) |sample| {
        const link_stats = sample.link_stats orelse continue;
        const reading: Reading = .{
            .time_ms = sample.time_ms,
            .value = @field(link_stats, @tagName(field)),
        };
        if (window_end) |previous| {
            assert(previous.time_ms <= reading.time_ms);
            if (reading.value < previous.value) window_start = reading;
        } else {
            window_start = reading;
        }
        window_end = reading;
    }
    const start = window_start orelse return null;
    const end = window_end orelse return null;
    // The window has no drop.
    assert(start.value <= end.value);
    assert(start.time_ms <= end.time_ms);
    const elapsed_ms = end.time_ms - start.time_ms;
    return stdx.calculatePerSecond(.{
        .earlier = start.value,
        .later = end.value,
        .elapsed_us = std.math.mul(u64, elapsed_ms, std.time.us_per_ms) catch return null,
        .scale = 0,
    });
}

/// This is the count's growth since its baseline.
/// It is `null` when either is unknown, or the count is below the baseline.
fn calculateCountIncrease(options: struct { count: ?u64, baseline: ?u64 }) ?u64 {
    const count = options.count orelse return null;
    const baseline = options.baseline orelse return null;
    return std.math.sub(u64, count, baseline) catch null;
}

/// This pads a line with spaces, as the kernel does.
fn padRouteLine(comptime fields: []const u8) []const u8 {
    assert(fields.len < route_line_size);
    const padding: [route_line_size - 1 - fields.len]u8 = @splat(' ');
    return fields ++ &padding ++ "\n";
}

/// This builds `/proc/net/route` for tests: the header, then the lines, each padded.
pub fn buildRouteText(comptime lines: []const []const u8) []const u8 {
    var text: []const u8 = padRouteLine("Iface\tDestination\tGateway \tFlags\tRefCnt\tUse" ++
        "\tMetric\tMask\t\tMTU\tWindow\tIRTT");
    for (lines) |line| text = text ++ padRouteLine(line);
    return text;
}

const route_line_default = "enp4s0\t00000000\t0101A8C0\t0003\t0\t0\t1002\t00000000\t0\t0\t0";

/// These are a node's `/proc/net/route` lines.
const route_text = buildRouteText(&.{
    route_line_default,
    "enp4s0\t0001A8C0\t00000000\t0001\t0\t0\t1002\t00FFFFFF\t0\t0\t0",
});

fn expectRoute(expected: ?[]const u8, text: []const u8) !void {
    const actual = parseRoute(text);
    if (expected) |name| {
        try std.testing.expectEqualStrings(name, actual orelse return error.TestUnexpectedResult);
    } else {
        try std.testing.expectEqual(null, actual);
    }
}

test "parseRoute" {
    try expectRoute("enp4s0", route_text);
}

test "parseRoute when several default routes exist" {
    const cases = [_]struct {
        metric_eth0: []const u8,
        metric_eth1: []const u8,
        interface_name: []const u8,
    }{
        .{ .metric_eth0 = "200", .metric_eth1 = "100", .interface_name = "eth1" },
        .{ .metric_eth0 = "100", .metric_eth1 = "100", .interface_name = "eth0" },
        .{ .metric_eth0 = "-1", .metric_eth1 = "4294", .interface_name = "eth1" },
        .{ .metric_eth0 = "-2147483648", .metric_eth1 = "2147483647", .interface_name = "eth1" },
    };
    inline for (cases) |case| {
        const text = comptime buildRouteText(&.{
            "eth0\t00000000\t0101A8C0\t0003\t0\t0\t" ++ case.metric_eth0 ++ "\t00000000\t0\t0\t0",
            "eth1\t00000000\t0101A8C0\t0003\t0\t0\t" ++ case.metric_eth1 ++ "\t00000000\t0\t0\t0",
        });
        try expectRoute(case.interface_name, text);
    }
}

test "parseRoute when no default route exists" {
    try expectRoute(null, comptime buildRouteText(&.{}));
    inline for ([_][]const u8{
        "*\t00000000\t00000000\t0001\t0\t0\t0\t00000000\t0\t0\t0",
        "eth0\t00000000\t00000000\t0201\t0\t0\t0\t00000000\t0\t0\t0",
        "eth0\t00000000\t0101A8C0\t0002\t0\t0\t100\t00000000\t0\t0\t0",
        "eth0\t00000000\t00000000\t0001\t0\t0\t100\t000000FF\t0\t0\t0",
        "eth0\t0001A8C0\t00000000\t0001\t0\t0\t100\t00000000\t0\t0\t0",
    }) |line| {
        try expectRoute(null, comptime buildRouteText(&.{line}));
        try expectRoute("enp4s0", comptime buildRouteText(&.{ line, route_line_default }));
    }
}

test "parseRoute when the name is the longest" {
    try expectRoute("abcdefghijklmno", comptime buildRouteText(&.{
        "abcdefghijklmno\t00000000\t0101A8C0\t0003\t0\t0\t0\t00000000\t0\t0\t0",
    }));
}

test "parseRoute when a line is bad" {
    inline for ([_][]const u8{
        "eth0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0",
        "eth0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\t0",
        "abcdefghijklmnop\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
        "\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
        "eth/0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
        "eth:0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
        "eth 0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
        ".\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
        "..\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
        "eth0\t0000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
        "eth0\t00000000\t0101A8C0\t003\t0\t0\t100\t00000000\t0\t0\t0",
        "eth0\t00000000\t0101A8C0\t000a\t0\t0\t100\t00000000\t0\t0\t0",
        "eth0\t00000000\t0101A8C0\t000G\t0\t0\t100\t00000000\t0\t0\t0",
        "eth0\t00000000\t0101A8C0\t0003\t0\t0\t2147483648\t00000000\t0\t0\t0",
        "eth0\t00000000\t0101A8C0\t0003\t0\t0\t-2147483649\t00000000\t0\t0\t0",
        "eth0\t00000000\t0101A8C0\t0003\t0\t0\t-0\t00000000\t0\t0\t0",
        "eth0\t00000000\t0101A8C0\t0003\t0\t0\t01\t00000000\t0\t0\t0",
        "eth0\t00000000\t0101A8C0\t0003\t0\t0\t+1\t00000000\t0\t0\t0",
        "eth0\t00000000\t0101A8C0\t0003\t0\t0\t100\t0000000\t0\t0\t0",
    }) |line| {
        try expectRoute(null, comptime buildRouteText(&.{line}));
        try expectRoute(null, comptime buildRouteText(&.{ line, route_line_default }));
    }
    try expectRoute(null, route_text ++ "\n");
}

test "parseRoute when the header is missing" {
    const header = route_text[0..route_line_size];
    const lines = route_text[route_line_size..];
    try expectRoute(null, lines);
    try expectRoute(null, lines[0..route_line_size] ++ header);
}

test "parseRoute when the text is cut" {
    for (0..route_text.len) |size| {
        const is_whole = size >= 2 * route_line_size and size % route_line_size == 0;
        try expectRoute(if (is_whole) "enp4s0" else null, route_text[0..size]);
    }
}

test "parseRoute when the text is damaged" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var text_buffer: [route_text.len]u8 = undefined;
    for (0..10_000) |_| {
        @memcpy(&text_buffer, route_text);
        for (0..random.intRangeAtMost(u32, 1, 8)) |_| {
            text_buffer[random.uintLessThan(usize, text_buffer.len)] = random.int(u8);
        }
        const interface_name = parseRoute(&text_buffer) orelse continue;
        try std.testing.expect(isInterfaceName(interface_name));
    }
}

/// These are the first lines of `/proc/net/dev`, which the parser skips.
const net_dev_header = "Inter-|   Receive  |  Transmit\n face |bytes    packets errs\n";

/// This is the line of `lo`, padded as the kernel pads it.
const net_dev_line_lo = "    lo:     100       2    0    0    0     0          0         0 " ++
    "     100       2    0    0    0     0       0          0\n";

/// This is a node's line of `enp4s0`, with the small counts 3 to 7 made up.
const net_dev_line_node = "enp4s0: 1809333898628 2157729945    3    4    0     0          0" ++
    "         5 1646441478023 1974264683    6    7    0     0       0          0\n";

/// This parses the line of the node's interface.
fn parseNetDevNode(text: []const u8) ?LinkStats {
    return parseNetDev(.{ .text = text, .interface_name = "enp4s0" });
}

test "parseNetDev" {
    const text = net_dev_header ++ net_dev_line_lo ++ net_dev_line_node;
    try std.testing.expectEqual(LinkStats{
        .rx_packets = 2157729945,
        .tx_packets = 1974264683,
        .rx_bytes = 1809333898628,
        .tx_bytes = 1646441478023,
        .rx_errors = 3,
        .tx_errors = 6,
        .rx_dropped = 4,
        .tx_dropped = 7,
    }, parseNetDevNode(text));
    const link_stats_lo = parseNetDev(.{ .text = text, .interface_name = "lo" });
    try std.testing.expectEqual(100, link_stats_lo.?.rx_bytes);
}

test "parseNetDev when the name is partial or absent" {
    const text = net_dev_header ++ net_dev_line_lo ++ net_dev_line_node;
    for ([_][]const u8{ "enp4s", "enp4s00", "p4s0", "4s", "eth0", "l", "o" }) |name| {
        try std.testing.expectEqual(null, parseNetDev(.{ .text = text, .interface_name = name }));
    }
}

test "parseNetDev when the name is the longest" {
    // The longest name has no padding before it.
    const name = "abcdefghijklmno";
    comptime assert(name.len == interface_name_size_max);
    const text = name ++ ": 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16\n";
    const link_stats = parseNetDev(.{ .text = text, .interface_name = name });
    try std.testing.expectEqual(10, link_stats.?.tx_packets);
}

test "parseNetDev when the text is cut" {
    const text = net_dev_header ++ net_dev_line_node;
    try std.testing.expect(parseNetDevNode(text) != null);
    // The cut line has no newline, so it is skipped whatever its numbers.
    try std.testing.expectEqual(null, parseNetDevNode(text[0 .. text.len - 1]));
    try std.testing.expectEqual(null, parseNetDevNode(""));
}

test "parseNetDev when a line is bad" {
    const bad_lines = [_][]const u8{
        "enp4s0: 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15\n",
        "enp4s0: 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17\n",
        "enp4s0: 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 x\n",
        "enp4s0: 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 -1\n",
        "enp4s0: 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 18446744073709551616\n",
    };
    inline for (bad_lines) |line| {
        try std.testing.expectEqual(null, parseNetDevNode(net_dev_header ++ line));
        // A good line after a bad one with the name does not count.
        try std.testing.expectEqual(null, parseNetDevNode(line ++ net_dev_line_node));
    }
    // A line without a colon has no name, so a good line after it counts.
    const line_no_colon = "enp4s0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16\n";
    try std.testing.expectEqual(null, parseNetDevNode(line_no_colon));
    try std.testing.expect(parseNetDevNode(line_no_colon ++ net_dev_line_node) != null);
    // A bad line of another interface does not matter.
    try std.testing.expect(parseNetDevNode("lo: x\n" ++ net_dev_line_node) != null);
}

test "parseNetDev when the text is damaged" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    for (0..10_000) |_| {
        var text_buffer: [net_dev_line_node.len]u8 = net_dev_line_node.*;
        for (0..random.intRangeAtMost(u32, 1, 8)) |_| {
            text_buffer[random.uintLessThan(usize, text_buffer.len)] = random.int(u8);
        }
        // A damaged line gives `null` or numbers, never a crash.
        if (parseNetDevNode(&text_buffer) != null) {
            // Only a whole line with the name gives numbers.
            try std.testing.expect(std.mem.endsWith(u8, &text_buffer, "\n"));
            try std.testing.expect(std.mem.startsWith(u8, &text_buffer, "enp4s0:"));
        }
    }
}

fn buildLinkStats(values: anytype) LinkStats {
    var link_stats = std.mem.zeroes(LinkStats);
    inline for (comptime std.meta.fieldNames(@TypeOf(values))) |name| {
        @field(link_stats, name) = @field(values, name);
    }
    return link_stats;
}

fn buildBytesSample(options: struct {
    time_ms: u64,
    rx_bytes: u64 = 0,
    tx_bytes: u64 = 0,
}) NetworkSample {
    const link_stats = buildLinkStats(.{
        .rx_bytes = options.rx_bytes,
        .tx_bytes = options.tx_bytes,
    });
    return .{ .time_ms = options.time_ms, .link_stats = link_stats };
}

test "Network.fromSamples" {
    const samples = [_]NetworkSample{
        .{ .time_ms = 0, .link_stats = null },
        buildBytesSample(.{ .time_ms = 250 }),
        .{ .time_ms = 3250, .link_stats = buildLinkStats(.{
            .rx_bytes = 300_000_000,
            .tx_bytes = 30_000,
            .rx_errors = 5,
            .tx_errors = 2,
            .rx_dropped = 10,
        }) },
    };
    const network = Network.fromSamples(&samples, .{
        .baseline = buildLinkStats(.{ .rx_errors = 1, .tx_errors = 1, .rx_dropped = 10 }),
    });
    try std.testing.expectEqual(Network{
        .receive_bytes_per_second = 100_000_000,
        .send_bytes_per_second = 10_000,
        .error_count = 7,
        .error_count_increase = 5,
        .drop_count = 10,
        .drop_count_increase = 0,
    }, network);
}

test "Network.fromSamples when the window is full" {
    // All bytes arrive in the first gap, so a rate that does not span the whole window shows.
    comptime assert(constants.sample_count_max == 13);
    var samples: [constants.sample_count_max]NetworkSample = undefined;
    for (&samples, 0..) |*sample, index| {
        const bytes: u64 = if (index == 0) 0 else 300_000_000;
        sample.* = buildBytesSample(.{
            .time_ms = index * 250,
            .rx_bytes = bytes,
            .tx_bytes = bytes,
        });
    }
    const network = Network.fromSamples(&samples, .{ .baseline = null });
    try std.testing.expectEqual(100_000_000, network.receive_bytes_per_second);
    try std.testing.expectEqual(100_000_000, network.send_bytes_per_second);
}

test "Network.fromSamples when a rate is unknown" {
    for ([_][]const NetworkSample{
        &.{},
        &.{
            buildBytesSample(.{ .time_ms = 0 }),
            .{ .time_ms = 250, .link_stats = null },
        },
        &.{buildBytesSample(.{ .time_ms = 0 })},
        &.{
            buildBytesSample(.{ .time_ms = 250 }),
            buildBytesSample(.{ .time_ms = 250, .rx_bytes = 1, .tx_bytes = 1 }),
        },
        &.{
            buildBytesSample(.{ .time_ms = 0 }),
            buildBytesSample(.{ .time_ms = std.math.maxInt(u64), .rx_bytes = 1, .tx_bytes = 1 }),
        },
    }) |samples| {
        const network = Network.fromSamples(samples, .{ .baseline = null });
        try std.testing.expectEqual(null, network.receive_bytes_per_second);
        try std.testing.expectEqual(null, network.send_bytes_per_second);
    }
}

test "Network.fromSamples when a count is unknown" {
    const cases = [_]struct {
        link_stats: ?LinkStats,
        baseline: ?LinkStats,
        error_count: ?u64,
        drop_count: ?u64,
    }{
        .{
            .link_stats = null,
            .baseline = null,
            .error_count = null,
            .drop_count = null,
        },
        .{
            .link_stats = buildLinkStats(.{ .rx_errors = 3, .tx_dropped = 4 }),
            .baseline = null,
            .error_count = 3,
            .drop_count = 4,
        },
        .{
            .link_stats = buildLinkStats(.{
                .rx_errors = std.math.maxInt(u64),
                .tx_errors = 1,
                .rx_dropped = 1,
            }),
            .baseline = buildLinkStats(.{ .rx_dropped = 2 }),
            .error_count = null,
            .drop_count = 1,
        },
    };
    for (cases) |case| {
        const samples = [_]NetworkSample{.{ .time_ms = 0, .link_stats = case.link_stats }};
        const expected: Network = .{
            .receive_bytes_per_second = null,
            .send_bytes_per_second = null,
            .error_count = case.error_count,
            .error_count_increase = null,
            .drop_count = case.drop_count,
            .drop_count_increase = null,
        };
        try std.testing.expectEqual(expected, Network.fromSamples(&samples, .{
            .baseline = case.baseline,
        }));
    }
}

test "Network.fromSamples when a counter goes down" {
    const cases = [_]struct {
        samples: []const NetworkSample,
        receive_bytes_per_second: ?u64,
        send_bytes_per_second: ?u64,
    }{
        .{
            .samples = &.{
                buildBytesSample(.{ .time_ms = 0, .rx_bytes = 900 }),
                buildBytesSample(.{ .time_ms = 1000, .rx_bytes = 950, .tx_bytes = 1000 }),
                buildBytesSample(.{ .time_ms = 2000, .rx_bytes = 0, .tx_bytes = 2000 }),
                buildBytesSample(.{ .time_ms = 3000, .rx_bytes = 1000, .tx_bytes = 3000 }),
            },
            .receive_bytes_per_second = 1000,
            .send_bytes_per_second = 1000,
        },
        .{
            .samples = &.{
                buildBytesSample(.{ .time_ms = 0, .rx_bytes = 900 }),
                buildBytesSample(.{ .time_ms = 1000, .rx_bytes = 0, .tx_bytes = 1000 }),
            },
            .receive_bytes_per_second = null,
            .send_bytes_per_second = 1000,
        },
        .{
            .samples = &.{
                buildBytesSample(.{ .time_ms = 0, .rx_bytes = 900 }),
                buildBytesSample(.{ .time_ms = 1000 }),
                buildBytesSample(.{ .time_ms = 2000, .rx_bytes = 500 }),
                buildBytesSample(.{ .time_ms = 3000, .rx_bytes = 100 }),
                buildBytesSample(.{ .time_ms = 4000, .rx_bytes = 300 }),
            },
            .receive_bytes_per_second = 200,
            .send_bytes_per_second = 0,
        },
        .{
            .samples = &.{
                buildBytesSample(.{ .time_ms = 0, .rx_bytes = 900, .tx_bytes = 5 }),
                .{ .time_ms = 1000, .link_stats = null },
                buildBytesSample(.{ .time_ms = 2000, .rx_bytes = 1000, .tx_bytes = 5 }),
            },
            .receive_bytes_per_second = 50,
            .send_bytes_per_second = 0,
        },
    };
    for (cases) |case| {
        const network = Network.fromSamples(case.samples, .{ .baseline = null });
        try std.testing.expectEqual(
            case.receive_bytes_per_second,
            network.receive_bytes_per_second,
        );
        try std.testing.expectEqual(case.send_bytes_per_second, network.send_bytes_per_second);
    }
}
