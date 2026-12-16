//! This runs the built `montop` from its own folder, as a user would, on the real kernel.
//! It holds no code of montop, so it tests the whole program.

const std = @import("std");
const testing = std.testing;
const Term = std.process.Child.Term;

/// This is above `json_size_max` in `src/json.zig`, the longest output of montop.
const output_size_max = 16 * 1024;

/// This is `window_ms` in `src/constants.zig`, the time from the first sample to the line.
const window_ms = 1_000;

test "montop --json" {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const start = std.Io.Timestamp.now(testing.io, .awake);
    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ try readMontopPath(&path_buffer), "--json" },
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(testing.io);

    try testing.io.sleep(.fromMilliseconds(window_ms / 2), .awake);
    try expectNoWorker(child.id.?);
    var stdout_buffer: [1]u8 = undefined;
    var stdout_reader = child.stdout.?.readerStreaming(testing.io, &stdout_buffer);
    _ = try stdout_reader.interface.peekByte();
    const duration_ms = start.untilNow(testing.io, .awake).toMilliseconds();
    const stdout = try stdout_reader.interface.allocRemaining(
        testing.allocator,
        .limited(output_size_max),
    );
    defer testing.allocator.free(stdout);
    const stderr = try readAll(child.stderr.?);
    defer testing.allocator.free(stderr);
    const term = try child.wait(testing.io);

    try testing.expectEqual(Term{ .exited = 0 }, term);
    try testing.expectEqualStrings("", stderr);
    try expectReportLine(stdout);
    // The clock of montop is in whole milliseconds, so the line may come 1 ms early.
    try testing.expect(duration_ms >= window_ms - 1);
}

test "montop --json when standard output is a file with bytes in it" {
    var directory = testing.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(testing.io, "output", .{});
    defer file.close(testing.io);
    try file.writeStreamingAll(testing.io, "a\n");
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;

    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ try readMontopPath(&path_buffer), "--json" },
        .stdout = .{ .file = file },
    });
    defer child.kill(testing.io);
    const term = try child.wait(testing.io);

    try testing.expectEqual(Term{ .exited = 0 }, term);
    const contents = try directory.dir.readFileAlloc(
        testing.io,
        "output",
        testing.allocator,
        .limited(output_size_max),
    );
    defer testing.allocator.free(contents);
    const line = std.mem.cutPrefix(u8, contents, "a\n") orelse return error.TestUnexpectedResult;
    try expectReportLine(line);
}

test "montop --json when standard output is closed" {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;

    var child = try std.process.spawn(testing.io, .{
        .argv = &.{ try readMontopPath(&path_buffer), "--json" },
        .stdout = .close,
        .stderr = .pipe,
    });
    defer child.kill(testing.io);
    const stderr = try readAll(child.stderr.?);
    defer testing.allocator.free(stderr);
    const term = try child.wait(testing.io);

    try testing.expectEqual(Term{ .exited = 3 }, term);
    try testing.expectEqualStrings("error: write failed\n", stderr);
}

test "montop when the command is not --json" {
    const cases = [_]struct {
        argument: ?[]const u8,
        exit_status: u8,
        stdout_start: []const u8,
        stderr: []const u8,
    }{
        .{
            .argument = "--help",
            .exit_status = 0,
            .stdout_start = "Usage:\n",
            .stderr = "",
        },
        .{
            .argument = "version",
            .exit_status = 0,
            .stdout_start = "montop version ",
            .stderr = "",
        },
        .{
            .argument = "--bad",
            .exit_status = 1,
            .stdout_start = "",
            .stderr = "error: unexpected argument: '--bad'\n",
        },
        .{
            .argument = null,
            .exit_status = 1,
            .stdout_start = "",
            .stderr = "error: montop has no screen\n",
        },
    };
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try readMontopPath(&path_buffer);
    for (cases) |case| {
        const argv: []const []const u8 =
            if (case.argument) |argument| &.{ path, argument } else &.{path};

        const result = try std.process.run(testing.allocator, testing.io, .{
            .argv = argv,
            .stdout_limit = .limited(output_size_max),
            .stderr_limit = .limited(output_size_max),
        });
        defer testing.allocator.free(result.stdout);
        defer testing.allocator.free(result.stderr);

        try testing.expectEqual(Term{ .exited = case.exit_status }, result.term);
        try testing.expect(std.mem.startsWith(u8, result.stdout, case.stdout_start));
        try testing.expectEqual(case.stdout_start.len == 0, result.stdout.len == 0);
        try testing.expectEqualStrings(case.stderr, result.stderr);
    }
}

fn readMontopPath(buffer: *[std.fs.max_path_bytes]u8) ![]const u8 {
    const directory_size = try std.process.executableDirPath(testing.io, buffer);
    const name = "/montop";
    if (directory_size + name.len > buffer.len) return error.NameTooLong;
    @memcpy(buffer[directory_size..][0..name.len], name);
    return buffer[0 .. directory_size + name.len];
}

fn readAll(file: std.Io.File) ![]u8 {
    var reader = file.readerStreaming(testing.io, &.{});
    return reader.interface.allocRemaining(testing.allocator, .limited(output_size_max));
}

/// An io_uring worker is a thread of the process (`create_io_thread` in `kernel/fork.c`).
fn expectNoWorker(pid: std.posix.pid_t) !void {
    const pid_max = std.math.maxInt(std.posix.pid_t);
    const path_longest = std.fmt.comptimePrint("/proc/{d}/status", .{pid_max});
    var path_buffer: [path_longest.len]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/proc/{d}/status", .{pid});
    // This holds the status file, even with long CPU and node masks.
    var status_buffer: [16 * 1024]u8 = undefined;
    const status = try std.Io.Dir.cwd().readFile(testing.io, path, &status_buffer);
    try testing.expect(status.len < status_buffer.len);
    // A process that exited has one thread too.
    try testing.expect(std.mem.find(u8, status, "\nState:\tZ") == null);
    try testing.expect(std.mem.find(u8, status, "\nThreads:\t1\n") != null);
}

/// This checks the shape of the line, as the unit tests check its values.
fn expectReportLine(line: []const u8) !void {
    try testing.expectEqual(1, std.mem.countScalar(u8, line, '\n'));
    try testing.expect(std.mem.endsWith(u8, line, "}\n"));
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
    defer parsed.deinit();
    try testing.expect(parsed.value == .object);
    const keys_expected = [_][]const u8{
        "montop_version", "chain",   "node",     "cpu",    "memory",
        "triedb",         "network", "services", "others",
    };
    const keys = parsed.value.object.keys();
    try testing.expectEqual(keys_expected.len, keys.len);
    for (keys_expected, keys) |key_expected, key| try testing.expectEqualStrings(key_expected, key);
}
