//! This writes the report as one line of JSON, for scripts and agents to read.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const cpu = @import("cpu.zig");
const metrics = @import("metrics.zig");
const network = @import("network.zig");
const node = @import("node.zig");
const service = @import("service.zig");
const stdx = @import("stdx.zig");
const Cpu = cpu.Cpu;
const Memory = @import("memory.zig").Memory;
const Network = network.Network;
const Node = node.Node;
const Others = service.Others;
const Report = @import("report.zig").Report;
const Service = service.Service;
const Triedb = @import("triedb.zig").Triedb;
const Unit = service.Unit;

/// This is the longest line in bytes, which the test "write when every value is longest" checks.
pub const json_size_max = 5751;

/// This writes the report into `json_buffer` as one line, ending in a newline.
/// An unknown value is written as `null`, not left out.
pub fn write(json_buffer: *[json_size_max]u8, report: *const Report) []const u8 {
    var writer: std.Io.Writer = .fixed(json_buffer);
    // Every line fits, as `json_size_max` is the longest.
    writeReport(&writer, report) catch unreachable;
    const line = writer.buffered();
    assert(std.mem.endsWith(u8, line, "\n"));
    return line;
}

fn writeReport(writer: *std.Io.Writer, report: *const Report) std.Io.Writer.Error!void {
    // A new `Report` field fails this, so the field is not forgotten below.
    comptime assert(std.meta.fieldNames(Report).len == 9);
    try writer.writeAll("{\"montop_version\":");
    try writeValue(writer, report.montop_version, 0);
    try writer.writeAll(",\"cpu\":");
    try writeObject(writer, &report.cpu);
    try writer.writeAll(",\"memory\":");
    if (report.memory) |*object| try writeObject(writer, object) else try writer.writeAll("null");
    try writer.writeAll(",\"network\":");
    try writeObject(writer, &report.network);
    try writer.writeAll(",\"triedb\":");
    try writeObject(writer, &report.triedb);
    // The list's length is `service_count_running`, so that field is not written.
    try writer.writeAll(",\"services\":[");
    const services = report.servicesRunning();
    assert(services.len <= service.service_count);
    for (services, 0..) |*row, index| {
        if (index > 0) try writer.writeByte(',');
        try writeObject(writer, row);
    }
    try writer.writeAll("],\"others\":");
    try writeObject(writer, &report.others);
    try writer.writeAll(",\"node\":");
    if (report.node) |*object| try writeObject(writer, object) else try writer.writeAll("null");
    try writer.writeAll("}\n");
}

/// This writes one object, like `cpu`, with all its fields in order.
fn writeObject(writer: *std.Io.Writer, object: anytype) std.Io.Writer.Error!void {
    const Object = std.meta.Child(@TypeOf(object));
    // These fields are stored as whole numbers and written with decimals, like 210 as 2.10.
    const scales = comptime switch (Object) {
        Cpu => .{
            .busy_count = cpu.busy_count_scale,
            .pressure_percent = constants.percent_scale,
            .frequency_ghz = cpu.frequency_ghz_scale,
            .temperature_celsius = cpu.temperature_celsius_scale,
        },
        Service, Others => .{ .cpu_busy_count = cpu.busy_count_scale },
        Node => .{
            .block_time_ms = node.block_time_ms_scale,
            .transactions_per_second = node.transactions_per_second_scale,
            .round_percent_vote = constants.percent_scale,
            .round_percent_timeout = constants.percent_scale,
            .round_percent_leader = constants.percent_scale,
            .stake_percent = constants.percent_scale,
        },
        else => .{},
    };
    inline for (comptime std.meta.fieldNames(@TypeOf(scales))) |name| {
        comptime assert(@hasField(Object, name));
    }
    const names = comptime std.meta.fieldNames(Object);
    comptime assert(names.len > 0);
    inline for (names, 0..) |name, index| {
        if (comptime std.mem.cutSuffix(u8, name, "_increase")) |count_name| {
            comptime assert(std.mem.eql(u8, names[index - 1], count_name));
        }
        try writer.writeAll((if (index == 0) "{\"" else ",\"") ++ name ++ "\":");
        const value = @field(object, name);
        if (@TypeOf(value) == ?[]const u8) {
            try writeText(writer, value, @field(text_sizes_max, name));
        } else {
            const scale = if (@hasField(@TypeOf(scales), name)) @field(scales, name) else 0;
            try writeValue(writer, value, scale);
        }
    }
    try writer.writeByte('}');
}

fn writeValue(
    writer: *std.Io.Writer,
    value_or_null: anytype,
    comptime scale: u8,
) std.Io.Writer.Error!void {
    const value = if (@typeInfo(@TypeOf(value_or_null)) == .optional)
        value_or_null orelse return writer.writeAll("null")
    else
        value_or_null;
    const Value = @TypeOf(value);
    if (scale > 0) comptime assert(@typeInfo(Value) == .int);
    switch (Value) {
        u16, u32, u64 => {
            var decimal_buffer: [stdx.format_decimal_size_max]u8 = undefined;
            try writer.writeAll(stdx.formatDecimal(&decimal_buffer, .{
                .value = value,
                .scale = scale,
            }));
        },
        metrics.Version => try writer.print("\"{d}.{d}.{d}\"", .{
            value.major,
            value.minor,
            value.patch,
        }),
        Unit => try writer.print("\"{s}\"", .{value.name()}),
        else => {
            comptime assert(@typeInfo(Value) == .@"enum");
            try writer.print("\"{s}\"", .{@tagName(value)});
        },
    }
}

/// This is the longest value of each text field, in bytes.
const text_sizes_max = .{
    .model = cpu.brand_size_max,
    .interface_name = network.interface_name_size_max,
};

/// A printable byte is written as 2 bytes at most, which `json_size_max` counts on.
fn writeText(
    writer: *std.Io.Writer,
    text_or_null: ?[]const u8,
    size_max: usize,
) std.Io.Writer.Error!void {
    const text = text_or_null orelse return writer.writeAll("null");
    assert(text.len <= size_max);
    for (text) |character| assert(std.ascii.isPrint(character));
    try std.json.Stringify.encodeJsonString(text, .{}, writer);
}

/// This makes an object with every field at its longest value in JSON.
fn buildLongest(comptime Object: type) Object {
    var object: Object = undefined;
    inline for (comptime std.meta.fieldNames(Object)) |name| {
        const Field = @FieldType(Object, name);
        const Value = if (@typeInfo(Field) == .optional) @typeInfo(Field).optional.child else Field;
        @field(object, name) = switch (@typeInfo(Value)) {
            .int => std.math.maxInt(Value),
            .@"enum" => findLongestTag(Value),
            // Each `"` is written as `\"`, the longest form of a printable byte.
            .pointer => &@as([@field(text_sizes_max, name)]u8, @splat('"')),
            .@"struct" => version_longest,
            // A report has no other kind of value.
            else => comptime unreachable,
        };
    }
    return object;
}

const version_longest: metrics.Version = .{
    .major = std.math.maxInt(u16),
    .minor = std.math.maxInt(u16),
    .patch = std.math.maxInt(u16),
};

fn findLongestTag(comptime Enum: type) Enum {
    var tag_longest = std.enums.values(Enum)[0];
    for (std.enums.values(Enum)) |tag| {
        if (@tagName(tag).len > @tagName(tag_longest).len) tag_longest = tag;
    }
    return tag_longest;
}

fn expectJsonLine(line: []const u8) !void {
    try std.testing.expect(try std.json.validate(std.testing.allocator, line));
    try std.testing.expectEqual(line.len - 1, std.mem.findScalar(u8, line, '\n'));
}

const services_example: [service.service_count]Service = services: {
    var services: [service.service_count]Service = undefined;
    services[0] = .{
        .unit = .monad_execution,
        .cpu_busy_count = 4120,
        .pin_count = 7,
        .memory_size_used = 17_179_869_184,
        .memory_size_cache = 268_435_456,
        .thread_count = 40,
    };
    services[1] = .{
        .unit = .monad_bft,
        .cpu_busy_count = 1050,
        .pin_count = null,
        .memory_size_used = 2_147_483_648,
        .memory_size_cache = 1_048_576,
        .thread_count = 29,
    };
    break :services services;
};

const report_example: Report = .{
    .montop_version = .{ .major = 0, .minor = 1, .patch = 2 },
    .cpu = .{
        .model = "Ryzen 9 9955HX",
        .count = 32,
        .busy_count = 5240,
        .pressure_percent = 123,
        .frequency_ghz = 450,
        .temperature_celsius = 4512,
        .thread_count = 1503,
    },
    .memory = .{
        .size_total = 66_571_993_088,
        .size_used = 22_011_707_392,
        .size_cache = 12_348_030_976,
        .size_free = 1_073_741_824,
        .hugepage_size_total = 31_138_512_896,
        .hugepage_size_used = 4_294_967_296,
        .swap_size_total = 0,
        .swap_size_used = 0,
    },
    .network = .{
        .interface_name = "enp4s0",
        .receive_bytes_per_second = 12_500_000,
        .send_bytes_per_second = 31_250_000,
        .error_count = 0,
        .error_count_increase = 0,
        .drop_count = 1206,
        .drop_count_increase = 3,
        .packet_count_lost = 1320,
        .packet_count_lost_increase = 579,
    },
    .triedb = .{
        .disk_size_total = 1_920_383_410_176,
        .disk_size_used = 412_316_860_416,
        .reads_per_second = 8412,
        .read_latency_us = 96,
        .read_latency_us_max = 140,
        .write_bytes_per_second = 52_428_800,
        .write_latency_us = 23,
    },
    .services = services_example,
    .service_count_running = 2,
    .others = .{ .cpu_busy_count = 70, .memory_size_used = 2_684_354_560, .thread_count = 1434 },
    .node = .{
        .role = .validator,
        .status = .live,
        .chain = .mainnet,
        .version = .{ .major = 0, .minor = 12, .patch = 3 },
        .uptime_us = 412_328_239_137,
        .block_number = 126_006_777,
        .block_age_ms = 250,
        .block_time_ms = 3002,
        .transactions_per_second = 13_333,
        .statesync_block_count_remaining = 0,
        .execution_lagging_count = 1451,
        .execution_lagging_count_increase = 2,
        .bad_state_root_count = 0,
        .bad_state_root_count_increase = 0,
        .round_percent_vote = 9977,
        .round_percent_timeout = 13,
        .round_percent_leader = 5,
        .round_timeout_count = 1768,
        .round_timeout_count_increase = 4,
        .local_timeout_count = 2033,
        .local_timeout_count_increase = 5,
        .vote_count_missed = 1305,
        .vote_count_missed_increase = 2,
        .vote_delay_ms_p50 = 76,
        .vote_delay_ms_p90 = 190,
        .vote_delay_ms_p99 = 295,
        .stake_percent = 120,
        .txpool_transaction_count = 3120,
        .txpool_drop_count_pool_full = 6,
        .txpool_drop_count_pool_full_increase = 1,
        .peer_count = 226,
        .validator_count_upstream = 3,
        .full_node_count_downstream = 18,
        .raptorcast_group_count = 7,
        .broadcast_latency_ms_p99 = 41,
        .udp_error_count_receive = 9,
        .udp_error_count_receive_increase = 8,
        .udp_error_count_send = 11,
        .udp_error_count_send_increase = 10,
        .udp_drop_count_egress = 13,
        .udp_drop_count_egress_increase = 12,
    },
};

const line_example =
    \\{"montop_version":"0.1.2",
++
    \\"cpu":{"model":"Ryzen 9 9955HX","count":32,"busy_count":5.240,"pressure_percent":1.23,
++
    \\"frequency_ghz":4.50,"temperature_celsius":45.12,"thread_count":1503},
++
    \\"memory":{"size_total":66571993088,"size_used":22011707392,"size_cache":12348030976,
++
    \\"size_free":1073741824,"hugepage_size_total":31138512896,"hugepage_size_used":4294967296,
++
    \\"swap_size_total":0,"swap_size_used":0},
++
    \\"network":{"interface_name":"enp4s0","receive_bytes_per_second":12500000,
++
    \\"send_bytes_per_second":31250000,"error_count":0,"error_count_increase":0,
++
    \\"drop_count":1206,"drop_count_increase":3,
++
    \\"packet_count_lost":1320,"packet_count_lost_increase":579},
++
    \\"triedb":{"disk_size_total":1920383410176,"disk_size_used":412316860416,
++
    \\"reads_per_second":8412,"read_latency_us":96,"read_latency_us_max":140,
++
    \\"write_bytes_per_second":52428800,"write_latency_us":23},
++
    \\"services":[{"unit":"monad-execution","cpu_busy_count":4.120,"pin_count":7,
++
    \\"memory_size_used":17179869184,"memory_size_cache":268435456,"thread_count":40},
++
    \\{"unit":"monad-bft","cpu_busy_count":1.050,"pin_count":null,
++
    \\"memory_size_used":2147483648,"memory_size_cache":1048576,"thread_count":29}],
++
    \\"others":{"cpu_busy_count":0.070,"memory_size_used":2684354560,"thread_count":1434},
++
    \\"node":{"role":"validator","status":"live","chain":"mainnet","version":"0.12.3",
++
    \\"uptime_us":412328239137,"block_number":126006777,"block_age_ms":250,
++
    \\"block_time_ms":300.2,"transactions_per_second":1333.3,
++
    \\"statesync_block_count_remaining":0,
++
    \\"execution_lagging_count":1451,"execution_lagging_count_increase":2,
++
    \\"bad_state_root_count":0,"bad_state_root_count_increase":0,
++
    \\"round_percent_vote":99.77,"round_percent_timeout":0.13,"round_percent_leader":0.05,
++
    \\"round_timeout_count":1768,"round_timeout_count_increase":4,
++
    \\"local_timeout_count":2033,"local_timeout_count_increase":5,
++
    \\"vote_count_missed":1305,"vote_count_missed_increase":2,
++
    \\"vote_delay_ms_p50":76,"vote_delay_ms_p90":190,"vote_delay_ms_p99":295,
++
    \\"stake_percent":1.20,"txpool_transaction_count":3120,
++
    \\"txpool_drop_count_pool_full":6,"txpool_drop_count_pool_full_increase":1,
++
    \\"peer_count":226,"validator_count_upstream":3,"full_node_count_downstream":18,
++
    \\"raptorcast_group_count":7,"broadcast_latency_ms_p99":41,
++
    \\"udp_error_count_receive":9,"udp_error_count_receive_increase":8,
++
    \\"udp_error_count_send":11,"udp_error_count_send_increase":10,
++
    \\"udp_drop_count_egress":13,"udp_drop_count_egress_increase":12}}
++ "\n";

test "write" {
    var json_buffer: [json_size_max]u8 = undefined;
    const line = write(&json_buffer, &report_example);
    try std.testing.expectEqualStrings(line_example, line);
    try expectJsonLine(line);
}

test "write when the model has a quote and a backslash" {
    var report = report_example;
    report.cpu.model = "\"Ryzen\" 9\\";

    var json_buffer: [json_size_max]u8 = undefined;
    const line = write(&json_buffer, &report);
    const model_json =
        \\"model":"\"Ryzen\" 9\\",
    ;
    try std.testing.expect(std.mem.find(u8, line, model_json) != null);
    try expectJsonLine(line);
}

test "write when nothing is known" {
    const report = std.mem.zeroes(Report);
    const line_expected =
        \\{"montop_version":"0.0.0",
    ++
        \\"cpu":{"model":null,"count":null,"busy_count":null,"pressure_percent":null,
    ++
        \\"frequency_ghz":null,"temperature_celsius":null,"thread_count":null},
    ++
        \\"memory":null,
    ++
        \\"network":{"interface_name":null,"receive_bytes_per_second":null,
    ++
        \\"send_bytes_per_second":null,"error_count":null,"error_count_increase":null,
    ++
        \\"drop_count":null,"drop_count_increase":null,
    ++
        \\"packet_count_lost":null,"packet_count_lost_increase":null},
    ++
        \\"triedb":{"disk_size_total":null,"disk_size_used":null,"reads_per_second":null,
    ++
        \\"read_latency_us":null,"read_latency_us_max":null,"write_bytes_per_second":null,
    ++
        \\"write_latency_us":null},
    ++
        \\"services":[],
    ++
        \\"others":{"cpu_busy_count":null,"memory_size_used":null,"thread_count":null},
    ++
        \\"node":null}
    ++ "\n";

    var json_buffer: [json_size_max]u8 = undefined;
    const line = write(&json_buffer, &report);
    try std.testing.expectEqualStrings(line_expected, line);
    try expectJsonLine(line);
}

test "write when the node values are unknown" {
    var report = report_example;
    report.node = std.mem.zeroes(Node);

    var json_buffer: [json_size_max]u8 = undefined;
    const line = write(&json_buffer, &report);
    const node_json = line[std.mem.find(u8, line, "\"node\":{").?..];
    // Every node value is `null` except `uptime_us`.
    const null_count = std.mem.count(u8, node_json, ":null");
    try std.testing.expectEqual(std.meta.fieldNames(Node).len - 1, null_count);
    try std.testing.expect(std.mem.find(u8, node_json, "\"uptime_us\":0,") != null);
    try std.testing.expectStringEndsWith(line, ":null}}\n");
    try expectJsonLine(line);
}

test "write when every value is longest" {
    var services: [service.service_count]Service = undefined;
    for (&services, std.enums.values(Unit)) |*row, unit| {
        row.* = buildLongest(Service);
        row.unit = unit;
    }
    const report: Report = .{
        .montop_version = version_longest,
        .cpu = buildLongest(Cpu),
        .memory = buildLongest(Memory),
        .network = buildLongest(Network),
        .triedb = buildLongest(Triedb),
        .services = services,
        .service_count_running = service.service_count,
        .others = buildLongest(Others),
        .node = buildLongest(Node),
    };

    var json_buffer: [json_size_max]u8 = undefined;
    const line = write(&json_buffer, &report);
    try std.testing.expectEqual(json_size_max, line.len);
    try expectJsonLine(line);
}
