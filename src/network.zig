//! This finds the interface of the default route in `/proc/net/route`.
//! It parses that interface's counters in `/proc/net/dev` and computes the network panel.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const stdx = @import("stdx.zig");

/// This is the 4 KiB page that one read of `/proc/net/route` fills at most (`fs/seq_file.c`).
pub const route_size_max = 32 * route_line_size;

/// This is `IFNAMSIZ` without its final zero (`include/uapi/linux/if.h`).
pub const interface_name_size_max = std.os.linux.IFNAMESIZE - 1;

/// This is the size of each route line, padded with spaces (`net/ipv4/fib_trie.c`).
const route_line_size = 128;

/// This is the field count of a route line (`net/ipv4/fib_trie.c`).
const route_field_count = 11;

/// This route flag (RTF) means the route rejects traffic (`include/uapi/linux/route.h`).
const RTF_REJECT = 0x0200;

/// This returns the default route's interface, like `enp4s0`: the lowest metric, then the first.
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
        if (route_default == null or route.metric < route_default.?.metric) route_default = route;
    }
    const route = route_default orelse return null;
    assert(isInterfaceName(route.interface_name));
    return route.interface_name;
}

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
    const has_interface = !std.mem.eql(u8, interface_name, "*");
    if (has_interface and !isInterfaceName(interface_name)) return null;
    const destination = parseHex(destination_text, 8) orelse return null;
    const flags = parseHex(flags_text, 4) orelse return null;
    const metric = parseMetric(metric_text) orelse return null;
    const mask = parseHex(mask_text, 8) orelse return null;
    return .{
        .interface_name = interface_name,
        .metric = metric,
        .is_default = has_interface and destination == 0 and mask == 0 and flags & RTF_REJECT == 0,
    };
}

/// This checks a name like the kernel's `dev_valid_name` does (`net/core/dev.c`).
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

fn isPrintable(text: []const u8) bool {
    for (text) |character| {
        if (!std.ascii.isPrint(character)) return false;
    }
    return true;
}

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

/// The kernel prints the `u32` metric as signed, negative above 2^31 - 1 (`net/ipv4/fib_trie.c`).
fn parseMetric(text: []const u8) ?u32 {
    if (std.mem.cutPrefix(u8, text, "-")) |digits| {
        const decimal = stdx.parseDecimal(digits) orelse return null;
        const magnitude = std.math.cast(u32, decimal) orelse return null;
        if (magnitude == 0 or magnitude > 1 << 31) return null;
        return 0 -% magnitude;
    }
    const metric = stdx.parseDecimal(text) orelse return null;
    return std.math.cast(u31, metric) orelse return null;
}

/// This holds the counters montop uses from one interface's line of `/proc/net/dev`.
/// The kernel adds `rx_missed_errors` to `rx_dropped` (`net/core/net-procfs.c`).
pub const LinkStats = struct {
    rx_bytes: u64,
    tx_bytes: u64,
    rx_errors: u64,
    tx_errors: u64,
    rx_dropped: u64,
    tx_dropped: u64,

    comptime {
        assert(@sizeOf(LinkStats) == 48);
    }
};

fn countErrors(link_stats: ?LinkStats) ?u64 {
    const stats = link_stats orelse return null;
    return std.math.add(u64, stats.rx_errors, stats.tx_errors) catch null;
}

fn countDrops(link_stats: ?LinkStats) ?u64 {
    const stats = link_stats orelse return null;
    return std.math.add(u64, stats.rx_dropped, stats.tx_dropped) catch null;
}

fn countLostPackets(options: struct {
    link_stats: ?LinkStats,
    udp_in_error_count: ?u64,
    packet_count_lost_dataplane: ?u64,
}) ?u64 {
    const link_stats = options.link_stats orelse return null;
    return stdx.calculateSum(&.{
        link_stats.rx_errors,
        link_stats.tx_errors,
        link_stats.rx_dropped,
        link_stats.tx_dropped,
        options.udp_in_error_count,
        options.packet_count_lost_dataplane,
    });
}

const net_dev_field_count = 16;

/// This returns the counters of one interface from `/proc/net/dev` (`net/core/net-procfs.c`).
/// A line is the name, a colon and 16 numbers: 8 receive counters, then 8 send counters.
/// It is `null` when no whole line has the name, or the first one's numbers are bad.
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
            .rx_errors = number_list[2],
            .rx_dropped = number_list[3],
            .tx_bytes = number_list[8],
            .tx_errors = number_list[10],
            .tx_dropped = number_list[11],
        };
    }
    return null;
}

/// This returns `InErrors` of `Udp:` from `/proc/net/snmp` (`net/ipv4/proc.c`).
pub fn parseSnmp(text: []const u8) ?u64 {
    _, const udp_text = std.mem.cut(u8, text, "\nUdp: ") orelse return null;
    const names_text, const rest = std.mem.cut(u8, udp_text, "\nUdp: ") orelse return null;
    const numbers_text, _ = std.mem.cutScalar(u8, rest, '\n') orelse return null;
    var names = std.mem.splitScalar(u8, names_text, ' ');
    var numbers = std.mem.splitScalar(u8, numbers_text, ' ');
    while (names.next()) |name| {
        const number_text = numbers.next() orelse return null;
        if (std.mem.eql(u8, name, "InErrors")) return stdx.parseDecimal(number_text);
    }
    return null;
}

pub const NetworkSample = struct { time_ms: u64, link_stats: ?LinkStats };

/// This holds what the network panel shows, with `null` for an unknown value.
pub const Network = struct {
    /// This is the default route's interface at startup.
    /// It is `null` when there is no default route or a byte is not printable.
    interface_name: ?[]const u8,
    receive_bytes_per_second: ?u64,
    send_bytes_per_second: ?u64,
    /// This is `rx_errors` plus `tx_errors`.
    error_count: ?u64,
    /// This is the growth of `error_count` in this session, summed across resets.
    error_count_increase: ?u64,
    /// This is `rx_dropped` plus `tx_dropped`.
    drop_count: ?u64,
    /// This is the growth of `drop_count` in this session, summed across resets.
    drop_count_increase: ?u64,
    packet_count_lost: ?u64,
    packet_count_lost_increase: ?u64,

    comptime {
        assert(@sizeOf(Network) == 144);
    }

    const unknown: Network = .{
        .interface_name = null,
        .receive_bytes_per_second = null,
        .send_bytes_per_second = null,
        .error_count = null,
        .error_count_increase = null,
        .drop_count = null,
        .drop_count_increase = null,
        .packet_count_lost = null,
        .packet_count_lost_increase = null,
    };

    pub fn fromSamples(samples: []const NetworkSample, options: struct {
        /// A name may hold bytes that are not printable (`dev_valid_name` in `net/core/dev.c`).
        interface_name: ?[]const u8,
        /// This holds each counter's growth, summed across resets.
        link_stats_increase: ?LinkStats,
        udp_in_error_count: ?u64,
        udp_in_error_count_increase: ?u64,
        packet_count_lost_dataplane: ?u64,
        packet_count_lost_dataplane_increase: ?u64,
    }) Network {
        assert(samples.len <= constants.sample_count_max);
        var network = unknown;
        if (options.interface_name) |name| {
            assert(isInterfaceName(name));
            if (isPrintable(name)) network.interface_name = name;
        }
        if (samples.len == 0) return network;
        for (samples[0 .. samples.len - 1], samples[1..]) |earlier, later| {
            assert(earlier.time_ms <= later.time_ms);
        }
        const link_stats = samples[samples.len - 1].link_stats orelse return network;

        network.receive_bytes_per_second = calculateBytesPerSecond(samples, .rx_bytes);
        network.send_bytes_per_second = calculateBytesPerSecond(samples, .tx_bytes);
        network.error_count = countErrors(link_stats);
        network.drop_count = countDrops(link_stats);
        // An increase shows only beside its count.
        if (network.error_count != null) {
            network.error_count_increase = countErrors(options.link_stats_increase);
        }
        if (network.drop_count != null) {
            network.drop_count_increase = countDrops(options.link_stats_increase);
        }
        network.packet_count_lost = countLostPackets(.{
            .link_stats = link_stats,
            .udp_in_error_count = options.udp_in_error_count,
            .packet_count_lost_dataplane = options.packet_count_lost_dataplane,
        });
        if (network.packet_count_lost != null) {
            network.packet_count_lost_increase = countLostPackets(.{
                .link_stats = options.link_stats_increase,
                .udp_in_error_count = options.udp_in_error_count_increase,
                .packet_count_lost_dataplane = options.packet_count_lost_dataplane_increase,
            });
        }
        return network;
    }
};

const Reading = struct { time_ms: u64, value: u64 };

/// This is the counter's growth per second from its last drop (a reset) to the newest sample.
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
        if (window_end == null or reading.value < window_end.?.value) window_start = reading;
        window_end = reading;
    }
    const start = window_start orelse return null;
    const end = window_end orelse return null;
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
        .{ .metric_eth0 = "100", .metric_eth1 = "200", .interface_name = "eth0" },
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
        "eth\x000\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
        "eth/0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
        "eth:0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
        "eth 0\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
        "eth\xA00\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0",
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

fn parseNetDevNode(text: []const u8) ?LinkStats {
    return parseNetDev(.{ .text = text, .interface_name = "enp4s0" });
}

test "parseNetDev" {
    const text = net_dev_header ++ net_dev_line_lo ++ net_dev_line_node;
    try std.testing.expectEqual(LinkStats{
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
    try std.testing.expectEqual(9, link_stats.?.tx_bytes);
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

const snmp_lines_ip = "Ip: Forwarding DefaultTTL InReceives\nIp: 1 64 3108932118\n";

const snmp_line_udp_names = "Udp: InDatagrams NoPorts InErrors OutDatagrams RcvbufErrors " ++
    "SndbufErrors InCsumErrors IgnoredMulti MemErrors\n";

const snmp_lines_udp_lite = "UdpLite: InDatagrams NoPorts InErrors OutDatagrams RcvbufErrors " ++
    "SndbufErrors InCsumErrors IgnoredMulti MemErrors\nUdpLite: 0 0 9 0 0 0 0 0 0\n";

pub fn buildSnmpText(comptime udp_numbers: []const u8) []const u8 {
    return snmp_lines_ip ++ snmp_line_udp_names ++ "Udp: " ++ udp_numbers ++ "\n" ++
        snmp_lines_udp_lite;
}

const snmp_text = buildSnmpText("3108930759 1 0 267 0 0 0 0 0");

test "parseSnmp" {
    const cases = [_]struct { text: []const u8, udp_in_error_count: u64 }{
        .{ .text = snmp_text, .udp_in_error_count = 0 },
        .{ .text = buildSnmpText("100 2 13 200 5 6 7 8 0"), .udp_in_error_count = 13 },
        .{
            .text = buildSnmpText("0 0 18446744073709551615 0 0 0 0 0 0"),
            .udp_in_error_count = std.math.maxInt(u64),
        },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.udp_in_error_count, parseSnmp(case.text));
    }
}

test "parseSnmp when the text is cut" {
    const udp_end = comptime std.mem.find(u8, snmp_text, "UdpLite:").?;
    for (0..snmp_text.len) |size| {
        const expected: ?u64 = if (size < udp_end) null else 0;
        try std.testing.expectEqual(expected, parseSnmp(snmp_text[0..size]));
    }
}

test "parseSnmp when a line is bad" {
    for ([_][]const u8{
        buildSnmpText("1 2"),
        buildSnmpText("1 2 -1 4 5 6 7 8 9"),
        buildSnmpText("1 2 01 4 5 6 7 8 9"),
        buildSnmpText("1 2 18446744073709551616 4 5 6 7 8 9"),
        snmp_lines_ip ++ "Udp: InDatagrams NoPorts InError OutDatagrams RcvbufErrors " ++
            "SndbufErrors InCsumErrors IgnoredMulti MemErrors\nUdp: 1 2 3 4 5 6 7 8 9\n" ++
            snmp_lines_udp_lite,
        snmp_lines_ip ++ snmp_line_udp_names ++ snmp_lines_udp_lite,
        snmp_lines_ip ++ snmp_lines_udp_lite,
    }) |text| try std.testing.expectEqual(null, parseSnmp(text));
}

test "parseSnmp when the text is damaged" {
    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    for (0..10_000) |_| {
        var text_buffer: [snmp_text.len]u8 = snmp_text.*;
        for (0..random.intRangeAtMost(u32, 1, 8)) |_| {
            text_buffer[random.uintLessThan(usize, text_buffer.len)] = random.int(u8);
        }
        _ = parseSnmp(&text_buffer);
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
            .tx_dropped = 3,
        }) },
    };
    const network = Network.fromSamples(&samples, .{
        .interface_name = "enp4s0",
        .link_stats_increase = buildLinkStats(.{
            .rx_errors = 8,
            .tx_errors = 1,
            .rx_dropped = 6,
            .tx_dropped = 4,
        }),
        .udp_in_error_count = 300,
        .udp_in_error_count_increase = 60,
        .packet_count_lost_dataplane = 1000,
        .packet_count_lost_dataplane_increase = 500,
    });
    try std.testing.expectEqualDeep(Network{
        .interface_name = "enp4s0",
        .receive_bytes_per_second = 100_000_000,
        .send_bytes_per_second = 10_000,
        .error_count = 7,
        .error_count_increase = 8 + 1,
        .drop_count = 13,
        .drop_count_increase = 10,
        .packet_count_lost = 5 + 2 + 10 + 3 + 300 + 1000,
        .packet_count_lost_increase = 8 + 1 + 6 + 4 + 60 + 500,
    }, network);
}

test "Network.fromSamples when the window is full" {
    // All bytes arrive in the first gap, so a rate that does not span the whole window shows.
    comptime assert(constants.sample_count_max == 11);
    var samples: [constants.sample_count_max]NetworkSample = undefined;
    for (&samples, 0..) |*sample, index| {
        const bytes: u64 = if (index == 0) 0 else 100_000_000;
        sample.* = buildBytesSample(.{
            .time_ms = index * 100,
            .rx_bytes = bytes,
            .tx_bytes = bytes,
        });
    }
    const network = Network.fromSamples(&samples, .{
        .interface_name = null,
        .link_stats_increase = null,
        .udp_in_error_count = null,
        .udp_in_error_count_increase = null,
        .packet_count_lost_dataplane = null,
        .packet_count_lost_dataplane_increase = null,
    });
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
        const network = Network.fromSamples(samples, .{
            .interface_name = null,
            .link_stats_increase = null,
            .udp_in_error_count = null,
            .udp_in_error_count_increase = null,
            .packet_count_lost_dataplane = null,
            .packet_count_lost_dataplane_increase = null,
        });
        try std.testing.expectEqual(null, network.receive_bytes_per_second);
        try std.testing.expectEqual(null, network.send_bytes_per_second);
    }
}

test "Network.fromSamples when a count or increase is unknown" {
    const cases = [_]struct {
        link_stats: ?LinkStats,
        link_stats_increase: ?LinkStats,
        error_count: ?u64,
        error_count_increase: ?u64,
        drop_count: ?u64,
        drop_count_increase: ?u64,
    }{
        .{
            .link_stats = null,
            .link_stats_increase = buildLinkStats(.{}),
            .error_count = null,
            .error_count_increase = null,
            .drop_count = null,
            .drop_count_increase = null,
        },
        .{
            .link_stats = buildLinkStats(.{ .rx_errors = 3, .tx_dropped = 4 }),
            .link_stats_increase = null,
            .error_count = 3,
            .error_count_increase = null,
            .drop_count = 4,
            .drop_count_increase = null,
        },
        .{
            .link_stats = buildLinkStats(.{
                .rx_errors = std.math.maxInt(u64),
                .tx_errors = 1,
                .rx_dropped = 1,
            }),
            .link_stats_increase = buildLinkStats(.{ .rx_dropped = 2 }),
            .error_count = null,
            .error_count_increase = null,
            .drop_count = 1,
            .drop_count_increase = 2,
        },
    };
    for (cases) |case| {
        const samples = [_]NetworkSample{.{ .time_ms = 0, .link_stats = case.link_stats }};
        const expected: Network = .{
            .interface_name = "enp4s0",
            .receive_bytes_per_second = null,
            .send_bytes_per_second = null,
            .error_count = case.error_count,
            .error_count_increase = case.error_count_increase,
            .drop_count = case.drop_count,
            .drop_count_increase = case.drop_count_increase,
            .packet_count_lost = null,
            .packet_count_lost_increase = null,
        };
        try std.testing.expectEqualDeep(expected, Network.fromSamples(&samples, .{
            .interface_name = "enp4s0",
            .link_stats_increase = case.link_stats_increase,
            .udp_in_error_count = null,
            .udp_in_error_count_increase = null,
            .packet_count_lost_dataplane = null,
            .packet_count_lost_dataplane_increase = null,
        }));
    }
}

test "Network.fromSamples when a lost packet source is unknown" {
    const link_stats = buildLinkStats(.{ .rx_errors = 1 });
    const cases = [_]struct {
        link_stats: ?LinkStats,
        udp_in_error_count: ?u64,
        packet_count_lost_dataplane: ?u64,
    }{
        .{ .link_stats = null, .udp_in_error_count = 2, .packet_count_lost_dataplane = 4 },
        .{ .link_stats = link_stats, .udp_in_error_count = null, .packet_count_lost_dataplane = 4 },
        .{ .link_stats = link_stats, .udp_in_error_count = 2, .packet_count_lost_dataplane = null },
    };
    for (cases) |case| {
        const samples = [_]NetworkSample{.{ .time_ms = 0, .link_stats = case.link_stats }};
        const network = Network.fromSamples(&samples, .{
            .interface_name = null,
            .link_stats_increase = buildLinkStats(.{ .rx_errors = 8 }),
            .udp_in_error_count = case.udp_in_error_count,
            .udp_in_error_count_increase = 16,
            .packet_count_lost_dataplane = case.packet_count_lost_dataplane,
            .packet_count_lost_dataplane_increase = 32,
        });
        try std.testing.expectEqual(null, network.packet_count_lost);
        try std.testing.expectEqual(null, network.packet_count_lost_increase);
    }
}

test "Network.fromSamples when a lost packet increase is unknown" {
    const link_stats_increase = buildLinkStats(.{ .rx_errors = 8 });
    const cases = [_]struct {
        link_stats_increase: ?LinkStats,
        udp_in_error_count_increase: ?u64,
        packet_count_lost_dataplane_increase: ?u64,
    }{
        .{
            .link_stats_increase = null,
            .udp_in_error_count_increase = 16,
            .packet_count_lost_dataplane_increase = 32,
        },
        .{
            .link_stats_increase = link_stats_increase,
            .udp_in_error_count_increase = null,
            .packet_count_lost_dataplane_increase = 32,
        },
        .{
            .link_stats_increase = link_stats_increase,
            .udp_in_error_count_increase = 16,
            .packet_count_lost_dataplane_increase = null,
        },
    };
    for (cases) |case| {
        const samples = [_]NetworkSample{
            .{ .time_ms = 0, .link_stats = buildLinkStats(.{ .rx_errors = 1 }) },
        };
        const network = Network.fromSamples(&samples, .{
            .interface_name = null,
            .link_stats_increase = case.link_stats_increase,
            .udp_in_error_count = 2,
            .udp_in_error_count_increase = case.udp_in_error_count_increase,
            .packet_count_lost_dataplane = 4,
            .packet_count_lost_dataplane_increase = case.packet_count_lost_dataplane_increase,
        });
        try std.testing.expectEqual(1 + 2 + 4, network.packet_count_lost);
        try std.testing.expectEqual(null, network.packet_count_lost_increase);
    }
}

test "Network.fromSamples when a lost packet sum overflows" {
    const samples = [_]NetworkSample{
        .{ .time_ms = 0, .link_stats = buildLinkStats(.{ .rx_errors = 1 }) },
    };
    const count_max = std.math.maxInt(u64);
    const cases = [_]struct {
        packet_count_lost_dataplane: u64,
        packet_count_lost_dataplane_increase: u64,
        packet_count_lost: ?u64,
        packet_count_lost_increase: ?u64,
    }{
        .{
            .packet_count_lost_dataplane = count_max - 1,
            .packet_count_lost_dataplane_increase = 0,
            .packet_count_lost = count_max,
            .packet_count_lost_increase = 1,
        },
        .{
            .packet_count_lost_dataplane = count_max,
            .packet_count_lost_dataplane_increase = 0,
            .packet_count_lost = null,
            .packet_count_lost_increase = null,
        },
        .{
            .packet_count_lost_dataplane = 0,
            .packet_count_lost_dataplane_increase = count_max - 1,
            .packet_count_lost = 1,
            .packet_count_lost_increase = count_max,
        },
        .{
            .packet_count_lost_dataplane = 0,
            .packet_count_lost_dataplane_increase = count_max,
            .packet_count_lost = 1,
            .packet_count_lost_increase = null,
        },
    };
    for (cases) |case| {
        const network = Network.fromSamples(&samples, .{
            .interface_name = null,
            .link_stats_increase = buildLinkStats(.{ .rx_errors = 1 }),
            .udp_in_error_count = 0,
            .udp_in_error_count_increase = 0,
            .packet_count_lost_dataplane = case.packet_count_lost_dataplane,
            .packet_count_lost_dataplane_increase = case.packet_count_lost_dataplane_increase,
        });
        try std.testing.expectEqual(case.packet_count_lost, network.packet_count_lost);
        try std.testing.expectEqual(
            case.packet_count_lost_increase,
            network.packet_count_lost_increase,
        );
    }
}

test "Network.fromSamples when the interface name is not printable" {
    const samples = [_]NetworkSample{
        .{ .time_ms = 0, .link_stats = buildLinkStats(.{ .rx_errors = 3 }) },
    };
    // A name has no space (`dev_valid_name`), so `!` (0x21) is its lowest printable byte.
    for ([_][]const u8{ "eth!", "eth~" }) |interface_name| {
        const network = Network.fromSamples(&samples, .{
            .interface_name = interface_name,
            .link_stats_increase = null,
            .udp_in_error_count = null,
            .udp_in_error_count_increase = null,
            .packet_count_lost_dataplane = null,
            .packet_count_lost_dataplane_increase = null,
        });
        try std.testing.expectEqualStrings(interface_name, network.interface_name.?);
    }
    for ([_][]const u8{ "eth\x1F", "\x1Beth", "eth\x7F", "eth\x80" }) |interface_name| {
        const network = Network.fromSamples(&samples, .{
            .interface_name = interface_name,
            .link_stats_increase = null,
            .udp_in_error_count = null,
            .udp_in_error_count_increase = null,
            .packet_count_lost_dataplane = null,
            .packet_count_lost_dataplane_increase = null,
        });
        try std.testing.expectEqual(null, network.interface_name);
        // The name is only a label, so the counters stay known.
        try std.testing.expectEqual(3, network.error_count);
    }
}

test "Network.fromSamples when an increase sum overflows" {
    const samples = [_]NetworkSample{
        .{ .time_ms = 0, .link_stats = buildLinkStats(.{ .rx_errors = 3, .tx_dropped = 4 }) },
    };
    const count_max = std.math.maxInt(u64);
    const cases = [_]struct { increase_rx: u64, count_increase: ?u64 }{
        .{ .increase_rx = count_max - 1, .count_increase = (count_max - 1) + 1 },
        .{ .increase_rx = count_max, .count_increase = null },
    };
    for (cases) |case| {
        const network = Network.fromSamples(&samples, .{
            .interface_name = null,
            .link_stats_increase = buildLinkStats(.{
                .rx_errors = case.increase_rx,
                .tx_errors = 1,
                .rx_dropped = case.increase_rx,
                .tx_dropped = 1,
            }),
            .udp_in_error_count = null,
            .udp_in_error_count_increase = null,
            .packet_count_lost_dataplane = null,
            .packet_count_lost_dataplane_increase = null,
        });
        try std.testing.expectEqual(case.count_increase, network.error_count_increase);
        try std.testing.expectEqual(case.count_increase, network.drop_count_increase);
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
        const network = Network.fromSamples(case.samples, .{
            .interface_name = null,
            .link_stats_increase = null,
            .udp_in_error_count = null,
            .udp_in_error_count_increase = null,
            .packet_count_lost_dataplane = null,
            .packet_count_lost_dataplane_increase = null,
        });
        try std.testing.expectEqual(
            case.receive_bytes_per_second,
            network.receive_bytes_per_second,
        );
        try std.testing.expectEqual(case.send_bytes_per_second, network.send_bytes_per_second);
    }
}
