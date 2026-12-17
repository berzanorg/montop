//! This parses the command line arguments into a command.
//! It holds the help text and writes the error line for a bad argument.

const std = @import("std");
const assert = std.debug.assert;
const stdx = @import("stdx.zig");

/// This is the port where monad-bft serves its metrics by default.
/// It comes from `monad-node-config/src/lib.rs` in monad-bft.
const port_default = 9143;

/// This is `--json` and `--port`, each at most once.
const argument_count_max = 2;

pub const help = std.fmt.comptimePrint(
    \\Usage:
    \\
    \\  montop [-h | --help]
    \\
    \\  montop [--json] [--port=<port>]
    \\
    \\  montop version
    \\
    \\Without --json, show the values on the terminal until q or Ctrl-C.
    \\
    \\Options:
    \\
    \\  -h, --help
    \\        Print this help and exit.
    \\
    \\  --json
    \\        Print the values as one JSON line after 1 second, then exit.
    \\
    \\  --port=<port>
    \\        The metrics port of monad-bft. Defaults to {d}.
    \\
, .{port_default});

pub const Command = union(enum) {
    run: Run,
    help,
    version,
    invalid: Invalid,

    pub const Run = struct { json: bool, port: u16 };

    /// This holds the whole argument as given, like `--port=0`.
    pub const Invalid = struct { reason: Reason, argument: []const u8 };

    pub const Reason = enum {
        unknown_subcommand,
        unexpected_argument,
        duplicate_argument,
        expected_value_separator,
        argument_requires_value,
        expected_port,
    };

    fn fromInvalid(reason: Reason, argument: []const u8) Command {
        return .{ .invalid = .{ .reason = reason, .argument = argument } };
    }
};

/// This returns the command, or the first bad argument.
/// With too many arguments, the first extra one is the bad one.
pub fn parse(arguments: []const [*:0]const u8) Command {
    if (arguments.len > argument_count_max) {
        return .fromInvalid(.unexpected_argument, std.mem.span(arguments[argument_count_max]));
    }
    assert(arguments.len <= argument_count_max);

    if (arguments.len > 0) {
        const first = std.mem.span(arguments[0]);
        const is_help = std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "--help");
        const is_version = std.mem.eql(u8, first, "version");
        if (is_help or is_version) {
            if (arguments.len > 1) {
                return .fromInvalid(.unexpected_argument, std.mem.span(arguments[1]));
            }
            return if (is_help) .help else .version;
        }
        if (!std.mem.startsWith(u8, first, "-")) {
            return .fromInvalid(.unknown_subcommand, first);
        }
    }

    var json = false;
    var port: ?u16 = null;
    for (arguments) |argument_pointer| {
        const argument = std.mem.span(argument_pointer);
        if (std.mem.eql(u8, argument, "--json")) {
            if (json) return .fromInvalid(.duplicate_argument, argument);
            json = true;
            continue;
        }

        const rest = std.mem.cutPrefix(u8, argument, "--port") orelse
            return .fromInvalid(.unexpected_argument, argument);
        if (rest.len > 0 and rest[0] != '=') {
            return .fromInvalid(.unexpected_argument, argument);
        }
        if (port != null) return .fromInvalid(.duplicate_argument, argument);

        const value = std.mem.cutPrefix(u8, rest, "=") orelse
            return .fromInvalid(.expected_value_separator, argument);
        if (value.len == 0) return .fromInvalid(.argument_requires_value, argument);
        port = parsePort(value) orelse return .fromInvalid(.expected_port, argument);
    }
    return .{ .run = .{ .json = json, .port = port orelse port_default } };
}

fn parsePort(text: []const u8) ?u16 {
    const decimal = stdx.parseDecimal(text) orelse return null;
    const port = std.math.cast(u16, decimal) orelse return null;
    return if (port == 0) null else port;
}

/// This writes the error line, like `error: unexpected argument: 'x'`.
pub fn writeInvalid(writer: *std.Io.Writer, invalid: Command.Invalid) std.Io.Writer.Error!void {
    const flag, const value =
        std.mem.cutScalar(u8, invalid.argument, '=') orelse .{ invalid.argument, "" };
    switch (invalid.reason) {
        .unknown_subcommand => {
            try writer.print("error: unknown subcommand: '{s}'\n", .{invalid.argument});
        },
        .unexpected_argument => {
            try writer.print("error: unexpected argument: '{s}'\n", .{invalid.argument});
        },
        .duplicate_argument => {
            try writer.print("error: {s}: duplicate argument\n", .{flag});
        },
        .expected_value_separator => {
            try writer.print("error: {s}: expected value separator '='\n", .{flag});
        },
        .argument_requires_value => {
            try writer.print("error: {s}: argument requires a value\n", .{flag});
        },
        .expected_port => {
            try writer.print("error: {s}: expected an integer from 1 to {d}, but found '{s}'\n", .{
                flag, std.math.maxInt(u16), value,
            });
        },
    }
}

test "parse" {
    const cases = [_]struct { arguments: []const [*:0]const u8, json: bool, port: u16 }{
        .{ .arguments = &.{}, .json = false, .port = port_default },
        .{ .arguments = &.{"--json"}, .json = true, .port = port_default },
        .{ .arguments = &.{"--port=1"}, .json = false, .port = 1 },
        .{ .arguments = &.{ "--port=65535", "--json" }, .json = true, .port = 65535 },
    };
    for (cases) |case| {
        const command: Command = .{ .run = .{ .json = case.json, .port = case.port } };
        try std.testing.expectEqualDeep(command, parse(case.arguments));
    }
    for ([_][*:0]const u8{ "-h", "--help" }) |argument| {
        try std.testing.expectEqualDeep(Command.help, parse(&.{argument}));
    }
    try std.testing.expectEqualDeep(Command.version, parse(&.{"version"}));
}

test "parse when an argument is unexpected" {
    const cases = [_]struct { arguments: []const [*:0]const u8, argument: []const u8 }{
        .{ .arguments = &.{ "--help", "--json" }, .argument = "--json" },
        .{ .arguments = &.{ "-h", "--json" }, .argument = "--json" },
        .{ .arguments = &.{ "--json", "--help" }, .argument = "--help" },
        .{ .arguments = &.{ "version", "--json" }, .argument = "--json" },
        .{ .arguments = &.{ "--json", "version" }, .argument = "version" },
        .{ .arguments = &.{ "--json", "foo" }, .argument = "foo" },
        .{ .arguments = &.{"-"}, .argument = "-" },
        .{ .arguments = &.{"--"}, .argument = "--" },
        .{ .arguments = &.{"-x"}, .argument = "-x" },
        .{ .arguments = &.{"--json=1"}, .argument = "--json=1" },
        .{ .arguments = &.{"--portx=1"}, .argument = "--portx=1" },
        .{ .arguments = &.{ "a", "b", "c" }, .argument = "c" },
        .{ .arguments = &.{ "--json", "--json", "--port=1" }, .argument = "--port=1" },
    };
    for (cases) |case| {
        const command: Command = .fromInvalid(.unexpected_argument, case.argument);
        try std.testing.expectEqualDeep(command, parse(case.arguments));
    }
}

test "parse when a subcommand is unknown" {
    for ([_][*:0]const u8{ "foo", "" }) |subcommand| {
        const command: Command = .fromInvalid(.unknown_subcommand, std.mem.span(subcommand));
        try std.testing.expectEqualDeep(command, parse(&.{subcommand}));
    }
}

test "parse when an argument is duplicated" {
    const cases = [_]struct { arguments: []const [*:0]const u8, argument: []const u8 }{
        .{ .arguments = &.{ "--json", "--json" }, .argument = "--json" },
        .{ .arguments = &.{ "--port=1", "--port=2" }, .argument = "--port=2" },
    };
    for (cases) |case| {
        const command: Command = .fromInvalid(.duplicate_argument, case.argument);
        try std.testing.expectEqualDeep(command, parse(case.arguments));
    }
}

test "parse when the port has no value" {
    const separator_missing: Command = .fromInvalid(.expected_value_separator, "--port");
    try std.testing.expectEqualDeep(separator_missing, parse(&.{"--port"}));
    try std.testing.expectEqualDeep(separator_missing, parse(&.{ "--port", "9143" }));
    const value_missing: Command = .fromInvalid(.argument_requires_value, "--port=");
    try std.testing.expectEqualDeep(value_missing, parse(&.{"--port="}));
}

test "parse when the port is bad" {
    for ([_][*:0]const u8{
        "--port=0",
        "--port=65536",
        "--port=09143",
        "--port=+1",
        "--port=-1",
        "--port=9_143",
        "--port=abc",
    }) |argument| {
        const command: Command = .fromInvalid(.expected_port, std.mem.span(argument));
        try std.testing.expectEqualDeep(command, parse(&.{argument}));
    }
}

/// This parses a port without `parseDecimal`, so the random test checks `parse` independently.
fn parsePortReference(text: []const u8) ?u16 {
    if (text.len == 0 or text[0] == '0') return null;
    if (std.mem.findNone(u8, text, "0123456789") != null) return null;
    return std.fmt.parseInt(u16, text, 10) catch null;
}

test "parse when the arguments are random" {
    const pieces = [_][]const u8{
        "--json", "--port=", "--port", "-h", "--help", "version", "", "x",
    };
    const value_alphabet = "0123456789+_x";
    const value_size_max = 6;
    const argument_size_max = "--port=".len + value_size_max;

    var generator = std.Random.DefaultPrng.init(42);
    const random = generator.random();
    var argument_buffers: [argument_count_max + 1][argument_size_max:0]u8 = undefined;
    var arguments: [argument_count_max + 1][*:0]const u8 = undefined;
    for (0..10_000) |_| {
        const argument_count = random.uintAtMost(usize, arguments.len);
        var json_count: u32 = 0;
        var port_count: u32 = 0;
        var port: u16 = port_default;
        var is_valid = argument_count <= argument_count_max;
        for (0..argument_count) |index| {
            var writer: std.Io.Writer = .fixed(&argument_buffers[index]);
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            try writer.writeAll(piece);
            if (std.mem.eql(u8, piece, "--port=")) {
                for (0..random.uintAtMost(usize, value_size_max)) |_| {
                    const character_index = random.uintLessThan(usize, value_alphabet.len);
                    try writer.writeByte(value_alphabet[character_index]);
                }
            }
            const argument = writer.buffered();
            argument_buffers[index][argument.len] = 0;
            arguments[index] = argument_buffers[index][0..argument.len :0];

            const value = std.mem.cutPrefix(u8, argument, "--port=") orelse "";
            if (std.mem.eql(u8, argument, "--json")) {
                json_count += 1;
            } else if (parsePortReference(value)) |argument_port| {
                port_count += 1;
                port = argument_port;
            } else {
                is_valid = false;
            }
        }
        if (json_count > 1 or port_count > 1) is_valid = false;

        switch (parse(arguments[0..argument_count])) {
            .run => |run| {
                try std.testing.expect(is_valid);
                try std.testing.expectEqual(json_count == 1, run.json);
                try std.testing.expectEqual(port, run.port);
            },
            .help => {
                try std.testing.expectEqual(1, argument_count);
                const argument = std.mem.span(arguments[0]);
                const is_help = std.mem.eql(u8, argument, "-h") or
                    std.mem.eql(u8, argument, "--help");
                try std.testing.expect(is_help);
            },
            .version => {
                try std.testing.expectEqual(1, argument_count);
                try std.testing.expectEqualStrings("version", std.mem.span(arguments[0]));
            },
            .invalid => |invalid| {
                try std.testing.expect(!is_valid);
                for (arguments[0..argument_count]) |argument| {
                    if (std.mem.eql(u8, std.mem.span(argument), invalid.argument)) break;
                } else return error.TestUnexpectedResult;
            },
        }
    }
}

test "writeInvalid" {
    const cases = [_]struct { reason: Command.Reason, argument: []const u8, text: []const u8 }{
        .{
            .reason = .unknown_subcommand,
            .argument = "foo",
            .text = "error: unknown subcommand: 'foo'\n",
        },
        .{
            .reason = .unexpected_argument,
            .argument = "--json=1",
            .text = "error: unexpected argument: '--json=1'\n",
        },
        .{
            .reason = .duplicate_argument,
            .argument = "--port=2",
            .text = "error: --port: duplicate argument\n",
        },
        .{
            .reason = .expected_value_separator,
            .argument = "--port",
            .text = "error: --port: expected value separator '='\n",
        },
        .{
            .reason = .argument_requires_value,
            .argument = "--port=",
            .text = "error: --port: argument requires a value\n",
        },
        .{
            .reason = .expected_port,
            .argument = "--port=0",
            .text = "error: --port: expected an integer from 1 to 65535, but found '0'\n",
        },
    };
    // This is room for the longest message, which is 66 bytes.
    const text_size_max = 128;
    var text_buffer: [text_size_max]u8 = undefined;
    for (cases) |case| {
        var writer: std.Io.Writer = .fixed(&text_buffer);
        try writeInvalid(&writer, .{ .reason = case.reason, .argument = case.argument });
        try std.testing.expectEqualStrings(case.text, writer.buffered());
    }
}
