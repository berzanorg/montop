//! This parses the command line, then ticks the monitor until it exits.

const std = @import("std");
const assert = std.debug.assert;
const cli = @import("cli.zig");
const IO = @import("io_linux.zig").IO;
const Monitor = @import("monitor.zig").MonitorType(IO);

const version_text = "montop version " ++ @import("build_zon").version ++ "\n";

/// This exit status names the failure even when standard error is closed.
const FatalReason = enum(u8) {
    cli = 1,
    io_uring_unavailable = 2,
    write_failed = 3,

    fn exit(reason: FatalReason) noreturn {
        std.process.exit(@backingInt(reason));
    }
};

/// This keeps the monitor off the stack.
var monitor: Monitor = undefined;

pub fn main(init: std.process.Init.Minimal) void {
    // Linux adds an empty program name when there is none (`fs/exec.c`).
    assert(init.args.vector.len >= 1);
    switch (cli.parse(init.args.vector[1..])) {
        .help => writeStdout(cli.help),
        .version => writeStdout(version_text),
        .invalid => |invalid| {
            // This fits most error lines in one write.
            var stderr_buffer: [256]u8 = undefined;
            var stderr = std.Io.File.stderr().writer(stdIo(), &stderr_buffer);
            cli.writeInvalid(&stderr.interface, invalid) catch {};
            stderr.interface.flush() catch {};
            FatalReason.cli.exit();
        },
        .run => |run| {
            if (!run.json) fatal(.cli, "montop has no screen");
            writeJson(run.port);
        },
    }
}

fn writeJson(port: u16) void {
    const io = IO.init() catch fatal(.io_uring_unavailable, "io_uring is unavailable");
    // Only the screen opens the terminal, so this cannot fail.
    monitor.init(io, port, .json) catch unreachable;
    const exit = while (true) {
        if (monitor.tick()) |exit| break exit;
        if (monitor.wait()) |exit| break exit;
    };
    switch (exit) {
        .line_written => {},
        .write_failed => fatal(.write_failed, "write failed"),
        // Only the screen can exit through the terminal.
        .quit, .not_foreground, .terminal_lost => unreachable,
    }
}

fn writeStdout(text: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(stdIo(), text) catch {
        fatal(.write_failed, "write failed");
    };
}

fn fatal(reason: FatalReason, comptime message: []const u8) noreturn {
    std.Io.File.stderr().writeStreamingAll(stdIo(), "error: " ++ message ++ "\n") catch {};
    reason.exit();
}

fn stdIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}
