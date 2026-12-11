//! This writes the report as one line of JSON, for scripts and agents to read.

const std = @import("std");
const assert = std.debug.assert;
const cpu = @import("cpu.zig");
const metrics = @import("metrics.zig");
const node = @import("node.zig");
const service = @import("service.zig");
const stdx = @import("stdx.zig");
const Cpu = cpu.Cpu;
const Memory = @import("memory.zig").Memory;
const Network = @import("network.zig").Network;
const Node = node.Node;
const Others = service.Others;
const Report = @import("report.zig").Report;
const Service = service.Service;
const Triedb = @import("triedb.zig").Triedb;
const Unit = service.Unit;

/// The longest line in bytes, with every value of the report at its type's largest.
/// The test "write when every value is longest" checks it.
pub const json_size_max = 5166;

/// This writes the report into `json_buffer` as one line, ending in a newline.
/// An unknown value is written as `null`, not left out.
pub fn write(json_buffer: *[json_size_max]u8, report: *const Report) []const u8 {
    var writer: std.Io.Writer = .fixed(json_buffer);
    // The test "write when every value is longest" shows that every line fits.
    writeReport(&writer, report) catch unreachable;
    const line = writer.buffered();
    assert(std.mem.endsWith(u8, line, "\n"));
    return line;
}

fn writeReport(writer: *std.Io.Writer, report: *const Report) std.Io.Writer.Error!void {
    // If `Report` gets a new field, this fails, so the field is not forgotten below.
    comptime assert(std.meta.fieldNames(Report).len == 9);
    try writeText(writer, "{\"montop_version\":");
    try writeValue(writer, report.montop_version, 0);
    try writeText(writer, ",\"cpu\":");
    try writeObject(writer, Cpu, &report.cpu);
    try writeText(writer, ",\"memory\":");
    if (report.memory) |*memory| {
        try writeObject(writer, Memory, memory);
    } else {
        try writeText(writer, "null");
    }
    try writeText(writer, ",\"network\":");
    try writeObject(writer, Network, &report.network);
    try writeText(writer, ",\"triedb\":");
    try writeObject(writer, Triedb, &report.triedb);
    // The list's length is `service_count_running`, so that field is not written.
    try writeText(writer, ",\"services\":[");
    const services = report.servicesRunning();
    assert(services.len <= service.service_count);
    for (services, 0..) |*row, index| {
        if (index > 0) try writer.writeByte(',');
        try writeObject(writer, Service, row);
    }
    try writeText(writer, "],\"others\":");
    try writeObject(writer, Others, &report.others);
    try writeText(writer, ",\"node\":");
    if (report.node) |*node_report| {
        try writeObject(writer, Node, node_report);
    } else {
        try writeText(writer, "null");
    }
    try writeText(writer, "}\n");
}

/// This writes one object, like `cpu`, with all its fields in order.
fn writeObject(
    writer: *std.Io.Writer,
    comptime Object: type,
    object: *const Object,
) std.Io.Writer.Error!void {
    // These fields are stored as whole numbers and written with decimals, like 210 as 2.10.
    const scales = comptime switch (Object) {
        Cpu => .{
            .busy_count = cpu.busy_count_scale,
            .frequency_ghz = cpu.frequency_ghz_scale,
            .temperature_celsius = cpu.temperature_celsius_scale,
        },
        Service, Others => .{ .cpu_busy_count = cpu.busy_count_scale },
        Node => .{
            .block_time_ms = node.block_time_ms_scale,
            .transactions_per_second = node.transactions_per_second_scale,
            .round_percent_vote = node.percent_scale,
            .round_percent_timeout = node.percent_scale,
            .round_percent_leader = node.percent_scale,
            .stake_percent = node.percent_scale,
        },
        else => .{},
    };
    inline for (comptime std.meta.fieldNames(@TypeOf(scales))) |name| {
        comptime assert(@hasField(Object, name));
    }
    const names = comptime std.meta.fieldNames(Object);
    comptime assert(names.len > 0);
    inline for (names, 0..) |name, index| {
        // Each `_increase` field must come right after its count field.
        if (comptime std.mem.cutSuffix(u8, name, "_increase")) |count_name| {
            comptime assert(std.mem.eql(u8, names[index - 1], count_name));
        }
        try writeText(writer, (if (index == 0) "{\"" else ",\"") ++ name ++ "\":");
        const scale = if (@hasField(@TypeOf(scales), name)) @field(scales, name) else 0;
        try writeValue(writer, @field(object, name), scale);
    }
    try writer.writeByte('}');
}

fn writeValue(
    writer: *std.Io.Writer,
    value_or_null: anytype,
    comptime scale: u8,
) std.Io.Writer.Error!void {
    const value = if (@typeInfo(@TypeOf(value_or_null)) == .optional)
        value_or_null orelse return writeText(writer, "null")
    else
        value_or_null;
    const Value = @TypeOf(value);
    if (scale > 0) comptime assert(@typeInfo(Value) == .int);
    switch (Value) {
        u16, u32, u64 => if (scale == 0) {
            try writer.print("{d}", .{value});
        } else {
            var decimal_buffer: [stdx.format_decimal_size_max]u8 = undefined;
            try writer.writeAll(stdx.formatDecimal(&decimal_buffer, .{
                .value = value,
                .scale = scale,
            }));
        },
        []const u8 => try writeModel(writer, value),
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

/// This writes fixed text faster than `writeAll`, since its length is known at compile time.
fn writeText(writer: *std.Io.Writer, comptime text: []const u8) std.Io.Writer.Error!void {
    (try writer.writableArray(text.len)).* = text[0..text.len].*;
}

/// This writes the CPU model, which holds only printable characters (see `cpu.parseModel`).
fn writeModel(writer: *std.Io.Writer, model: []const u8) std.Io.Writer.Error!void {
    assert(model.len <= cpu.brand_size_max);
    for (model) |character| assert(std.ascii.isPrint(character));
    try writer.writeByte('"');
    var rest = model;
    // In printable text, JSON escapes only these two (RFC 8259, section 7).
    while (std.mem.findAny(u8, rest, "\"\\")) |index| {
        try writer.writeAll(rest[0..index]);
        try writer.writeAll(&.{ '\\', rest[index] });
        rest = rest[index + 1 ..];
    }
    try writer.writeAll(rest);
    try writer.writeByte('"');
}

test "writeModel" {
    const cases = [_]struct { model: []const u8, json: []const u8 }{
        .{ .model = "Ryzen 9 9955HX", .json = "\"Ryzen 9 9955HX\"" },
        .{ .model = "a\"b\\c", .json = "\"a\\\"b\\\\c\"" },
        .{ .model = "\"x\\", .json = "\"\\\"x\\\\\"" },
    };
    for (cases) |case| {
        var json_buffer: [2 * cpu.brand_size_max + 2]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&json_buffer);
        try writeModel(&writer, case.model);
        try std.testing.expectEqualStrings(case.json, writer.buffered());
    }
}

fn buildUnknown(comptime Object: type) Object {
    var object: Object = undefined;
    inline for (comptime std.meta.fieldNames(Object)) |name| @field(object, name) = null;
    return object;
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
            .pointer => &model_longest,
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

/// Each `"` is written as `\"`, so a model made only of quotes is the longest.
const model_longest: [cpu.brand_size_max]u8 = @splat('"');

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
        .cpu_busy_count = 412,
        .memory_size_used = 17_179_869_184,
        .memory_size_cache = 268_435_456,
        .thread_count = 40,
    };
    services[1] = .{
        .unit = .monad_bft,
        .cpu_busy_count = 105,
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
        .busy_count = 524,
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
        .receive_bytes_per_second = 12_500_000,
        .send_bytes_per_second = 31_250_000,
        .error_count = 0,
        .error_count_increase = 0,
        .drop_count = 1206,
        .drop_count_increase = 3,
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
    .others = .{ .cpu_busy_count = 7, .memory_size_used = 2_684_354_560, .thread_count = 1434 },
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
    \\"cpu":{"model":"Ryzen 9 9955HX","count":32,"busy_count":5.24,"frequency_ghz":4.50,
++
    \\"temperature_celsius":45.12,"thread_count":1503},
++
    \\"memory":{"size_total":66571993088,"size_used":22011707392,"size_cache":12348030976,
++
    \\"size_free":1073741824,"hugepage_size_total":31138512896,"hugepage_size_used":4294967296,
++
    \\"swap_size_total":0,"swap_size_used":0},
++
    \\"network":{"receive_bytes_per_second":12500000,"send_bytes_per_second":31250000,
++
    \\"error_count":0,"error_count_increase":0,"drop_count":1206,"drop_count_increase":3},
++
    \\"triedb":{"disk_size_total":1920383410176,"disk_size_used":412316860416,
++
    \\"reads_per_second":8412,"read_latency_us":96,"read_latency_us_max":140,
++
    \\"write_bytes_per_second":52428800,"write_latency_us":23},
++
    \\"services":[{"unit":"monad-execution","cpu_busy_count":4.12,
++
    \\"memory_size_used":17179869184,"memory_size_cache":268435456,"thread_count":40},
++
    \\{"unit":"monad-bft","cpu_busy_count":1.05,"memory_size_used":2147483648,
++
    \\"memory_size_cache":1048576,"thread_count":29}],
++
    \\"others":{"cpu_busy_count":0.07,"memory_size_used":2684354560,"thread_count":1434},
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

test "write when nothing is known" {
    const report: Report = .{
        .montop_version = .{ .major = 0, .minor = 1, .patch = 2 },
        .cpu = buildUnknown(Cpu),
        .memory = null,
        .network = buildUnknown(Network),
        .triedb = buildUnknown(Triedb),
        .services = undefined,
        .service_count_running = 0,
        .others = buildUnknown(Others),
        .node = null,
    };
    const line_expected =
        \\{"montop_version":"0.1.2",
    ++
        \\"cpu":{"model":null,"count":null,"busy_count":null,"frequency_ghz":null,
    ++
        \\"temperature_celsius":null,"thread_count":null},
    ++
        \\"memory":null,
    ++
        \\"network":{"receive_bytes_per_second":null,"send_bytes_per_second":null,
    ++
        \\"error_count":null,"error_count_increase":null,"drop_count":null,
    ++
        \\"drop_count_increase":null},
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
    var node_report: Node = undefined;
    inline for (comptime std.meta.fieldNames(Node)) |name| {
        if (@typeInfo(@FieldType(Node, name)) == .optional) @field(node_report, name) = null;
    }
    // Every node value can be `null` except `uptime_us`.
    node_report.uptime_us = 7;
    const report: Report = .{
        .montop_version = .{ .major = 0, .minor = 1, .patch = 2 },
        .cpu = buildUnknown(Cpu),
        .memory = null,
        .network = buildUnknown(Network),
        .triedb = buildUnknown(Triedb),
        .services = undefined,
        .service_count_running = 0,
        .others = buildUnknown(Others),
        .node = node_report,
    };

    var json_buffer: [json_size_max]u8 = undefined;
    const line = write(&json_buffer, &report);
    const node_start = "\"node\":{\"role\":null,\"status\":null,\"chain\":null," ++
        "\"version\":null,\"uptime_us\":7,\"block_number\":null,";
    try std.testing.expect(std.mem.find(u8, line, node_start) != null);
    const node_end = "\"udp_drop_count_egress_increase\":null}}\n";
    try std.testing.expectStringEndsWith(line, node_end);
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
