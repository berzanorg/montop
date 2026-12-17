//! This parses the command line, then ticks the monitor until it exits.

const std = @import("std");
const assert = std.debug.assert;
const cli = @import("cli.zig");
const IO = @import("io_linux.zig").IO;
const Monitor = @import("monitor.zig").MonitorType(IO);
const Mode = @import("monitor.zig").Mode;

const version_text = "montop version " ++ @import("build_zon").version ++ "\n";

/// This exit status names the failure even when standard error is closed.
const FatalReason = enum(u8) {
    cli = 1,
    io_uring_unavailable = 2,
    write_failed = 3,
    no_terminal = 4,
    not_foreground = 5,
    terminal_lost = 6,
    out_of_resources = 7,

    fn exit(reason: FatalReason) noreturn {
        std.process.exit(@backingInt(reason));
    }
};

/// This keeps the monitor off the stack.
var monitor: Monitor = undefined;

pub fn main(init: std.process.Init.Minimal) void {
    // A crash this early must leave the terminal alone.
    monitor.terminal.state = .normal;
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
        .run => |run| runMonitor(run),
    }
}

fn runMonitor(run: cli.Command.Run) void {
    const mode: Mode = if (run.json) .json else .screen;
    if (mode == .screen and !isStdoutTerminal()) {
        fatal(.cli, "standard output is not a terminal; use --json");
    }
    const io = IO.init() catch |err| switch (err) {
        error.NotSupported,
        error.PermissionDenied,
        => fatal(.io_uring_unavailable, "io_uring is unavailable"),
        error.SystemResources => fatal(.out_of_resources, "out of resources"),
    };
    monitor.init(io, run.port, mode) catch |err| switch (err) {
        error.NoTerminal => fatal(.no_terminal, "no controlling terminal; use --json"),
        error.NotForeground => fatal(.not_foreground, "not in the foreground"),
        error.TerminalLost => fatal(.terminal_lost, "terminal lost"),
        error.SystemResources => fatal(.out_of_resources, "out of resources"),
    };
    const exit = while (true) {
        if (monitor.tick()) |exit| break exit;
        if (monitor.wait()) |exit| break exit;
    };
    switch (exit) {
        .line_written => assert(mode == .json),
        .quit => assert(mode == .screen),
        .write_failed => fatal(.write_failed, "write failed"),
        .not_foreground => fatal(.not_foreground, "not in the foreground"),
        .terminal_lost => fatal(.terminal_lost, "terminal lost"),
    }
}

fn isStdoutTerminal() bool {
    // The call fails only when canceled, which nothing does here.
    return std.Io.File.stdout().isTty(stdIo()) catch unreachable;
}

pub const panic = std.debug.FullPanic(panicAfterRestore);

fn panicAfterRestore(message: []const u8, first_trace_address: ?usize) noreturn {
    monitor.terminal.restore(&monitor.io);
    std.debug.defaultPanic(message, first_trace_address);
}

pub const debug = struct {
    /// Zig calls this on a crash signal, so the terminal is restored before the crash report.
    pub fn handleSegfault(
        address: ?usize,
        name: []const u8,
        context: ?std.debug.CpuContextPtr,
    ) noreturn {
        monitor.terminal.restore(&monitor.io);
        std.debug.defaultHandleSegfault(address, name, context);
    }
};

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
