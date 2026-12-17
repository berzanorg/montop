//! This runs the built `montop` from its own folder, as a user would, on the real kernel.
//! It holds no code of montop, so it tests the whole program.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const testing = std.testing;
const Term = std.process.Child.Term;

/// A test reads a few frames of 80 x 24 cells, each under 40 KiB.
const output_size_max = 1024 * 1024;

/// This is `window_ms` in `src/constants.zig`, the time from the first sample to the line.
const window_ms = 1_000;

/// A good run takes under a second, so only a broken one waits this long and fails.
const timeout_ms = 10_000;

/// A shell gives this to a command it cannot find, so it matches no status that a test expects.
const child_failure_status = 127;

/// These are `enter_bytes` in `src/terminal.zig`, which enter the screen.
const enter_bytes = "\x1b[?1049h" ++ "\x1b[?25l";

/// These are `restore_bytes` in `src/terminal.zig`, which give the terminal back.
const restore_bytes = "\x18" ++ "\x1b[?2026l" ++ "\x1b[0m" ++ "\x1b[?25h" ++ "\x1b[?1049l";

/// These are `sync_end_bytes` in `src/screen.zig`, which end every frame.
const sync_end_bytes = "\x1b[?2026l";

const Job = enum {
    foreground,
    background,
    /// This has no controlling terminal, as when a service manager starts the program.
    detached,
    /// The file limit allows only stdin, stdout and stderr.
    fd_exhausted,
};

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
            .stderr = "error: standard output is not a terminal; use --json\n",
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

test "montop" {
    const master = try openMaster();
    defer _ = linux.close(master);
    const termios = try readTermios(master);
    const pid = try spawnOnTerminal(master, .foreground);
    errdefer killChild(pid);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(testing.allocator);

    try readMaster(master, &output, .{ .needle = sync_end_bytes });
    try testing.expectEqual(1, linux.write(master, "q", 1));
    try readMaster(master, &output, .{ .needle = null });

    try testing.expectEqual(Term{ .exited = 0 }, try waitChild(pid));
    try testing.expect(std.mem.startsWith(u8, output.items, enter_bytes));
    try testing.expect(std.mem.endsWith(u8, output.items, restore_bytes));
    try testing.expectEqual(termios, try readTermios(master));
}

test "montop when it gets SIGTERM" {
    const master = try openMaster();
    defer _ = linux.close(master);
    const termios = try readTermios(master);
    const pid = try spawnOnTerminal(master, .foreground);
    errdefer killChild(pid);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(testing.allocator);

    try readMaster(master, &output, .{ .needle = enter_bytes });
    try testing.expectEqual(.SUCCESS, linux.errno(linux.kill(pid, .TERM)));
    try readMaster(master, &output, .{ .needle = null });

    try testing.expectEqual(Term{ .exited = 0 }, try waitChild(pid));
    try testing.expect(std.mem.endsWith(u8, output.items, restore_bytes));
    try testing.expectEqual(termios, try readTermios(master));
}

test "montop when the terminal hangs up" {
    const master = try openMaster();
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(testing.allocator);
    const pid = spawn: {
        errdefer _ = linux.close(master);
        const pid = try spawnOnTerminal(master, .foreground);
        errdefer killChild(pid);
        try readMaster(master, &output, .{ .needle = enter_bytes });
        break :spawn pid;
    };
    errdefer killChild(pid);

    // Closing the master hangs up the slave (`pty_close` in `drivers/tty/pty.c`).
    _ = linux.close(master);

    try testing.expectEqual(Term{ .exited = 6 }, try waitChild(pid));
}

test "montop when it gets SIGSEGV" {
    const master = try openMaster();
    defer _ = linux.close(master);
    const termios = try readTermios(master);
    const pid = try spawnOnTerminal(master, .foreground);
    errdefer killChild(pid);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(testing.allocator);

    try readMaster(master, &output, .{ .needle = enter_bytes });
    try testing.expectEqual(.SUCCESS, linux.errno(linux.kill(pid, .SEGV)));
    try readMaster(master, &output, .{ .needle = null });

    try testing.expectEqual(Term{ .signal = .ABRT }, try waitChild(pid));
    const message_start = restore_bytes ++ "Segmentation fault at address ";
    try testing.expect(std.mem.find(u8, output.items, message_start) != null);
    try testing.expectEqual(termios, try readTermios(master));
}

test "montop when it is not in the foreground" {
    const master = try openMaster();
    defer _ = linux.close(master);
    const termios = try readTermios(master);
    const pid = try spawnOnTerminal(master, .background);
    errdefer killChild(pid);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(testing.allocator);

    try readMaster(master, &output, .{ .needle = null });

    try testing.expectEqual(Term{ .exited = 5 }, try waitChild(pid));
    try testing.expectEqualStrings("error: not in the foreground\r\n", output.items);
    try testing.expectEqual(termios, try readTermios(master));
}

test "montop when there is no controlling terminal" {
    const master = try openMaster();
    defer _ = linux.close(master);
    const pid = try spawnOnTerminal(master, .detached);
    errdefer killChild(pid);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(testing.allocator);

    try readMaster(master, &output, .{ .needle = null });

    try testing.expectEqual(Term{ .exited = 4 }, try waitChild(pid));
    try testing.expectEqualStrings("error: no controlling terminal; use --json\r\n", output.items);
}

test "montop when no file descriptor is left" {
    const master = try openMaster();
    defer _ = linux.close(master);
    const pid = try spawnOnTerminal(master, .fd_exhausted);
    errdefer killChild(pid);
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(testing.allocator);

    try readMaster(master, &output, .{ .needle = null });

    try testing.expectEqual(Term{ .exited = 7 }, try waitChild(pid));
    try testing.expectEqualStrings("error: out of resources\r\n", output.items);
}

test "montop when standard output is closed" {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;

    var child = try std.process.spawn(testing.io, .{
        .argv = &.{try readMontopPath(&path_buffer)},
        .stdout = .close,
        .stderr = .pipe,
    });
    defer child.kill(testing.io);
    const stderr = try readAll(child.stderr.?);
    defer testing.allocator.free(stderr);
    const term = try child.wait(testing.io);

    const stderr_expected = "error: standard output is not a terminal; use --json\n";
    try testing.expectEqual(Term{ .exited = 1 }, term);
    try testing.expectEqualStrings(stderr_expected, stderr);
}

fn readMontopPath(buffer: *[std.fs.max_path_bytes]u8) ![:0]const u8 {
    const directory_size = try std.process.executableDirPath(testing.io, buffer);
    const name = "/montop";
    if (directory_size + name.len + 1 > buffer.len) return error.NameTooLong;
    @memcpy(buffer[directory_size..][0..name.len], name);
    buffer[directory_size + name.len] = 0;
    return buffer[0 .. directory_size + name.len :0];
}

fn openMaster() !i32 {
    const flags: linux.O = .{
        .ACCMODE = .RDWR,
        .NOCTTY = true,
        .CLOEXEC = true,
        .NONBLOCK = true,
    };
    const result = linux.open("/dev/ptmx", flags, 0);
    switch (linux.errno(result)) {
        .NOENT, .ACCES, .PERM => return error.SkipZigTest,
        else => {},
    }
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    assert(result <= std.math.maxInt(i32));
    const master: i32 = @intCast(result);
    errdefer _ = linux.close(master);
    // A new slave is locked until the master unlocks it (`pty_set_lock` in `drivers/tty/pty.c`).
    const lock: c_int = 0;
    const lock_result = linux.ioctl(master, linux.T.IOCSPTLCK, @intFromPtr(&lock));
    try testing.expectEqual(.SUCCESS, linux.errno(lock_result));
    // This is the smallest screen that shows the boxes, so frames stay small.
    const winsize: std.posix.winsize = .{ .row = 24, .col = 80, .xpixel = 0, .ypixel = 0 };
    const size_result = linux.ioctl(master, linux.T.IOCSWINSZ, @intFromPtr(&winsize));
    try testing.expectEqual(.SUCCESS, linux.errno(size_result));
    return master;
}

fn spawnOnTerminal(master: i32, job: Job) !linux.pid_t {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try readMontopPath(&path_buffer);
    const result = linux.fork();
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    if (result == 0) execMontop(master, job, path);
    assert(result <= std.math.maxInt(linux.pid_t));
    return @intCast(result);
}

/// The child makes only system calls, as a fork keeps the locks of the runner's other threads.
fn execMontop(master: i32, job: Job, path: [:0]const u8) noreturn {
    const core_size_max: linux.rlimit = .{ .cur = 0, .max = 0 };
    exitOnFailure(linux.setrlimit(.CORE, &core_size_max));
    exitOnFailure(linux.setsid());
    // A session leader takes a terminal it opens (`tty_open` in `drivers/tty/tty_io.c`).
    const flags: linux.O = .{ .ACCMODE = .RDWR, .NOCTTY = job == .detached, .CLOEXEC = true };
    const slave = linux.ioctl(master, linux.T.IOCGPTPEER, @as(u32, @bitCast(flags)));
    exitOnFailure(slave);
    assert(slave <= std.math.maxInt(i32));
    if (job == .background) moveToBackground();
    for ([_]i32{ 0, 1, 2 }) |fd| exitOnFailure(linux.dup2(@intCast(slave), fd));
    // Stdin, stdout and stderr use up this limit, so io_uring gets none (`man 2 getrlimit`).
    const fd_count_max: linux.rlimit = .{ .cur = 3, .max = 3 };
    if (job == .fd_exhausted) exitOnFailure(linux.setrlimit(.NOFILE, &fd_count_max));
    const argv = [_:null]?[*:0]const u8{path};
    const envp = [_:null]?[*:0]const u8{};
    _ = linux.execve(path, &argv, &envp);
    linux.exit_group(child_failure_status);
}

/// The parent waits and ends with its child's status, so the test sees that status.
fn moveToBackground() void {
    const result = linux.fork();
    exitOnFailure(result);
    if (result == 0) {
        exitOnFailure(linux.setpgid(0, 0));
        return;
    }
    var status: i32 = undefined;
    exitOnFailure(linux.waitpid(-1, &status, 0));
    const bits: u32 = @bitCast(status);
    if (!linux.W.IFEXITED(bits)) linux.exit_group(child_failure_status);
    linux.exit_group(linux.W.EXITSTATUS(bits));
}

fn exitOnFailure(result: usize) void {
    if (linux.errno(result) != .SUCCESS) linux.exit_group(child_failure_status);
}

fn killChild(pid: linux.pid_t) void {
    _ = linux.kill(pid, .KILL);
    var status: i32 = undefined;
    _ = linux.waitpid(pid, &status, 0);
}

fn waitChild(pid: linux.pid_t) !Term {
    const pidfd_result = linux.pidfd_open(pid, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(pidfd_result));
    assert(pidfd_result <= std.math.maxInt(i32));
    const pidfd: i32 = @intCast(pidfd_result);
    defer _ = linux.close(pidfd);
    // A pidfd polls as readable when its process ends (`man 2 pidfd_open`).
    var poll_fds = [_]linux.pollfd{.{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&poll_fds, poll_fds.len, timeout_ms) == 0) return error.Timeout;
    var status: i32 = undefined;
    const result = linux.waitpid(pid, &status, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    const bits: u32 = @bitCast(status);
    if (linux.W.IFEXITED(bits)) return .{ .exited = linux.W.EXITSTATUS(bits) };
    return .{ .signal = linux.W.TERMSIG(bits) };
}

/// A closed slave reads as `EIO` after its last bytes (`n_tty_read` in `drivers/tty/n_tty.c`).
fn readMaster(
    master: i32,
    output: *std.ArrayList(u8),
    options: struct { needle: ?[]const u8 },
) !void {
    const needle = options.needle;
    const start = std.Io.Timestamp.now(testing.io, .awake);
    while (output.items.len < output_size_max) {
        if (needle != null and std.mem.find(u8, output.items, needle.?) != null) return;
        const elapsed_ms = start.untilNow(testing.io, .awake).toMilliseconds();
        if (elapsed_ms >= timeout_ms) return error.Timeout;
        var poll_fds = [_]linux.pollfd{.{ .fd = master, .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&poll_fds, poll_fds.len, @intCast(timeout_ms - elapsed_ms));
        var buffer: [4096]u8 = undefined;
        const result = linux.read(master, &buffer, buffer.len);
        switch (linux.errno(result)) {
            .SUCCESS => try output.appendSlice(testing.allocator, buffer[0..result]),
            .AGAIN => {},
            .IO => return,
            else => return error.Unexpected,
        }
    }
    return error.StreamTooLong;
}

/// A master gives its slave's termios, even after the slave closed (`drivers/tty/tty_ioctl.c`).
fn readTermios(master: i32) !linux.termios {
    // The kernel fills only the start of the struct (`include/uapi/asm-generic/termbits.h`).
    var termios = std.mem.zeroes(linux.termios);
    const result = linux.ioctl(master, linux.T.CGETS, @intFromPtr(&termios));
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    return termios;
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
