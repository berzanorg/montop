//! This puts the controlling terminal in raw mode.
//! It reads the keys and signals of the terminal and writes its frames.
//! It restores the terminal before every exit, so the shell is never left in raw mode.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const Completion = @import("io.zig").Completion;
const Dimensions = @import("io.zig").Dimensions;

/// This is the most bytes one terminal read takes, more than any escape sequence a key sends.
const key_size_max = 64;

/// This is the most signals one signalfd read takes, as signals seldom come together.
/// More signals wait for the next read.
const signal_record_count_max = 4;

const signal_record_size = @sizeOf(linux.signalfd_siginfo);

comptime {
    // Linux checks the same size (`signalfd_copyinfo` in `fs/signalfd.c`).
    assert(signal_record_size == 128);
}

/// These signals wait for the signalfd read instead of running their actions.
/// A blocked `TTOU` lets a background termios write go on (`drivers/tty/tty_jobctrl.c`).
const signals_blocked = signals: {
    var set = linux.sigemptyset();
    for ([_]linux.SIG{
        .HUP,  .INT,  .QUIT, .USR1, .USR2, .PIPE,  .ALRM,
        .TERM, .CONT, .TSTP, .TTIN, .TTOU, .WINCH,
    }) |signal| linux.sigaddset(&set, signal);
    break :signals set;
};

/// These bytes switch to the alternate screen and hide the cursor.
const enter_bytes = "\x1b[?1049h" ++ "\x1b[?25l";

/// These bytes end a half frame, reset the colors, show the cursor and leave the alternate screen.
const restore_bytes = "\x18" ++ "\x1b[?2026l" ++ "\x1b[0m" ++ "\x1b[?25h" ++ "\x1b[?1049l";

pub const InitError = error{
    /// This means the process has no controlling terminal.
    NoTerminal,
    /// This means another process group is in the foreground.
    NotForeground,
    /// This means the terminal hung up or stopped answering.
    TerminalLost,
    /// This means the kernel had no memory or no file descriptor left for the signalfd.
    SystemResources,
};

pub const Key = enum {
    quit,
    redraw,

    /// This returns the key of the bytes of one read, or `null` unless they are one key alone.
    pub fn fromBytes(bytes: []const u8) ?Key {
        if (bytes.len != 1) return null;
        return switch (bytes[0]) {
            // Raw mode turns off `ISIG`, so Ctrl-C comes as the byte 0x03, not as `SIGINT`.
            'q', 0x03 => .quit,
            // This is Ctrl-L.
            0x0c => .redraw,
            else => null,
        };
    }
};

/// This is what happened to the terminal.
pub const Event = union(enum) {
    /// This says if the process is in the foreground after a continue or a failed read.
    /// It is `null` when the process cannot tell, as after a hang up.
    foreground: ?bool,
    quit,
    /// This is a hang up.
    lost,
    resize,
};

/// This is what the caller does next.
pub const Action = enum {
    /// This means draw everything again.
    redraw,
    quit,
    not_foreground,
    terminal_lost,

    /// A foreground that cannot be told means the terminal is lost.
    pub fn fromEvent(event: Event) Action {
        return switch (event) {
            .foreground => |foreground| {
                const is_foreground = foreground orelse return .terminal_lost;
                return if (is_foreground) .redraw else .not_foreground;
            },
            .quit => .quit,
            .lost => .terminal_lost,
            .resize => .redraw,
        };
    }
};

/// This makes the terminal for one IO, like `io_linux.IO` or `io_simulated.IO`.
pub fn TerminalType(comptime IO: type) type {
    return struct {
        const Terminal = @This();

        /// This is `normal` until `init` saves the termios, so `restore` is safe from the start.
        pub const State = union(enum) {
            normal,
            raw: Raw,
        };

        pub const Raw = struct { termios_saved: linux.termios };

        /// This says if a frame is being written.
        pub const Frame = union(enum) {
            idle,
            /// These are the bytes not written yet, which the caller keeps until `idle`.
            writing: []const u8,
        };

        state: State,
        /// This is the controlling terminal, read and written through the ring.
        fd: i32,
        signalfd: i32,
        dimensions: Dimensions,
        /// The caller skips a frame while the last one is still writing.
        frame: Frame,
        is_terminal_read_in_flight: bool,
        is_signalfd_read_in_flight: bool,
        key_buffer: [key_size_max]u8,
        signal_buffer: [signal_record_count_max]linux.signalfd_siginfo,

        comptime {
            assert(@sizeOf(Terminal) == 664);
        }

        /// This fills the terminal in place, as the kernel reads into its buffers.
        /// Each error closes what it opened and leaves the terminal as it was.
        pub fn init(terminal: *Terminal, io: *IO) InitError!void {
            terminal.* = .{
                .state = .normal,
                .fd = undefined,
                .signalfd = undefined,
                .dimensions = undefined,
                .frame = .idle,
                .is_terminal_read_in_flight = false,
                .is_signalfd_read_in_flight = false,
                .key_buffer = undefined,
                .signal_buffer = undefined,
            };
            // The signals are blocked first, so none stops or ends the process while it is raw.
            terminal.signalfd =
                io.openSignalfd(signals_blocked) orelse return error.SystemResources;
            errdefer io.close(terminal.signalfd);
            terminal.fd = io.openTerminal() orelse return error.NoTerminal;
            errdefer io.close(terminal.fd);
            const is_foreground = io.readForeground(terminal.fd) orelse return error.TerminalLost;
            if (!is_foreground) return error.NotForeground;
            const termios = io.readTermios(terminal.fd) orelse return error.TerminalLost;
            // The state is raw before raw mode, so a crash from here on restores the terminal.
            terminal.state = .{ .raw = .{ .termios_saved = termios } };
            errdefer terminal.leaveRaw(io);
            if (!terminal.enterRaw(io)) return error.TerminalLost;
            terminal.dimensions = io.readDimensions(terminal.fd) orelse return error.TerminalLost;
        }

        /// This closes both files for the tests, as the program exits without it.
        /// A file whose read is in flight stays open, as Linux cancels the read with the ring.
        pub fn deinit(terminal: *Terminal, io: *IO) void {
            assert(terminal.frame == .idle);
            if (!terminal.is_terminal_read_in_flight) io.close(terminal.fd);
            if (!terminal.is_signalfd_read_in_flight) io.close(terminal.signalfd);
            terminal.* = undefined;
        }

        /// This queues the terminal read and the signalfd read, each unless it is in flight.
        pub fn queue(terminal: *Terminal, io: *IO) void {
            assert(terminal.state == .raw);
            if (!terminal.is_terminal_read_in_flight) {
                io.queueRead(.{ .operation = .terminal_read }, terminal.fd, &terminal.key_buffer);
                terminal.is_terminal_read_in_flight = true;
            }
            if (!terminal.is_signalfd_read_in_flight) {
                const buffer = std.mem.asBytes(&terminal.signal_buffer);
                io.queueRead(.{ .operation = .signalfd_read }, terminal.signalfd, buffer);
                terminal.is_signalfd_read_in_flight = true;
            }
        }

        pub fn queueFrame(terminal: *Terminal, io: *IO, bytes: []const u8) void {
            assert(terminal.state == .raw);
            assert(terminal.frame == .idle);
            assert(bytes.len > 0);
            terminal.queueFrameWrite(io, bytes);
        }

        /// This returns what to do after the completion of a read or a frame write.
        /// It restores the terminal before it returns an exit.
        pub fn complete(terminal: *Terminal, io: *IO, completion: Completion) ?Action {
            assert(completion.user_data.slot == 0);
            assert(completion.user_data.generation == 0);
            const action = switch (completion.user_data.operation) {
                .terminal_read => terminal.completeTerminalRead(io, completion.result),
                .signalfd_read => terminal.completeSignalfdRead(io, completion.result),
                .frame_write => terminal.completeFrameWrite(io, completion.result),
                // The terminal queues only its two reads and the frame write.
                .file_read, .inotify_read, .socket, .line_write => unreachable,
            } orelse return null;
            switch (action) {
                .redraw => {},
                .quit, .not_foreground, .terminal_lost => terminal.leaveRaw(io),
            }
            return action;
        }

        /// This returns the action of a terminal read.
        /// After an exit the terminal is normal, so a late read does nothing.
        fn completeTerminalRead(terminal: *Terminal, io: *IO, result: i32) ?Action {
            assert(terminal.is_terminal_read_in_flight);
            terminal.is_terminal_read_in_flight = false;
            if (terminal.state == .normal) return null;
            if (result > 0) {
                const size: usize = @intCast(result);
                assert(size <= terminal.key_buffer.len);
                const key = Key.fromBytes(terminal.key_buffer[0..size]) orelse return null;
                return switch (key) {
                    .quit => .quit,
                    .redraw => .redraw,
                };
            }
            // A hang up gives 0 (`hung_up_tty_read` in `drivers/tty/tty_io.c`).
            if (result == 0) return .terminal_lost;
            return switch (linux.errno(result)) {
                // With `SIGTTIN` blocked, the background gives `EIO` (`drivers/tty/tty_jobctrl.c`).
                // A hang up can give it too, so the foreground tells which.
                .IO => terminal.applyEvent(io, .{ .foreground = io.readForeground(terminal.fd) }),
                // A worker can return `EAGAIN` when the ring stops polling (`io_uring/poll.c`).
                // The ring gives `ECANCELED` when it cannot start a worker (`io_uring/io-wq.c`).
                .AGAIN, .CANCELED => null,
                else => .terminal_lost,
            };
        }

        /// This returns the action of the signals of one read, handled in read order.
        /// The first exit wins.
        /// A failed read does nothing, as the next `queue` reads again.
        fn completeSignalfdRead(terminal: *Terminal, io: *IO, result: i32) ?Action {
            assert(terminal.is_signalfd_read_in_flight);
            terminal.is_signalfd_read_in_flight = false;
            if (terminal.state == .normal) return null;
            // A worker can return `EAGAIN` when the ring stops polling (`io_uring/poll.c`).
            if (result < 0) return null;
            const size: usize = @intCast(result);
            var action: ?Action = null;
            for (terminal.signal_buffer[0 .. size / signal_record_size]) |record| {
                const event: Event = switch (@as(linux.SIG, @fromBackingInt(record.signo))) {
                    .TERM, .INT, .QUIT, .USR1, .USR2, .ALRM => .quit,
                    .HUP => .lost,
                    .WINCH => .resize,
                    .CONT => .{ .foreground = io.readForeground(terminal.fd) },
                    // These would stop or end the process while the terminal is raw.
                    .TSTP, .TTIN, .TTOU, .PIPE => continue,
                    // The signalfd gives only the signals of its set (`fs/signalfd.c`).
                    else => unreachable,
                };
                action = terminal.applyEvent(io, event);
                if (action != .redraw) return action;
            }
            return action;
        }

        /// This queues the rest of a frame that is not written whole.
        /// After an exit the terminal is normal, so the rest is dropped.
        fn completeFrameWrite(terminal: *Terminal, io: *IO, result: i32) ?Action {
            const rest = terminal.frame.writing;
            terminal.frame = .idle;
            if (terminal.state == .normal) return null;
            const size: usize = if (result > 0) @intCast(result) else switch (linux.errno(result)) {
                // A signal can stop the write before any byte (`drivers/tty/n_tty.c`).
                // A worker can return `EAGAIN` when the ring stops polling (`io_uring/poll.c`).
                // The ring gives `ECANCELED` when it cannot start a worker (`io_uring/io-wq.c`).
                .INTR, .AGAIN, .CANCELED => 0,
                // A hang up gives `EIO` (`hung_up_tty_write` in `drivers/tty/tty_io.c`).
                // A result of 0 is lost too, as its rest would be written forever.
                else => return .terminal_lost,
            };
            assert(size <= rest.len);
            // A rest queued here before an exit never runs, as nothing is submitted after an exit.
            if (size < rest.len) terminal.queueFrameWrite(io, rest[size..]);
            return null;
        }

        /// This returns the action of an event, after it enters again or reads the size.
        /// A redraw that cannot do either has lost the terminal.
        fn applyEvent(terminal: *Terminal, io: *IO, event: Event) Action {
            const action: Action = .fromEvent(event);
            if (action != .redraw) return action;
            // A shell may reset the terminal while the process is stopped.
            if (event == .foreground and !terminal.enterRaw(io)) return .terminal_lost;
            // The background gets no `SIGWINCH` (`tty_do_resize` in `drivers/tty/tty_io.c`).
            terminal.dimensions = io.readDimensions(terminal.fd) orelse return .terminal_lost;
            return .redraw;
        }

        fn queueFrameWrite(terminal: *Terminal, io: *IO, bytes: []const u8) void {
            assert(terminal.frame == .idle);
            assert(bytes.len > 0);
            io.queueWrite(.{ .operation = .frame_write }, terminal.fd, bytes);
            terminal.frame = .{ .writing = bytes };
        }

        /// This puts the terminal in raw mode from the saved termios and writes the enter bytes.
        /// It returns `false` unless the bytes went whole.
        fn enterRaw(terminal: *Terminal, io: *IO) bool {
            var termios = terminal.state.raw.termios_saved;
            termios.lflag.ECHO = false;
            termios.lflag.ICANON = false;
            termios.lflag.ISIG = false;
            termios.iflag.IXON = false;
            termios.oflag.OPOST = false;
            // A read waits for one byte and takes all that wait (`drivers/tty/n_tty.c`).
            termios.cc[@backingInt(linux.V.MIN)] = 1;
            termios.cc[@backingInt(linux.V.TIME)] = 0;
            io.writeTermios(terminal.fd, termios);
            const size = io.writeTerminal(terminal.fd, enter_bytes) orelse return false;
            return size == enter_bytes.len;
        }

        /// A crash can call this at any moment, so it does nothing unless the terminal is raw.
        pub fn restore(terminal: *Terminal, io: *IO) void {
            switch (terminal.state) {
                .normal => {},
                .raw => terminal.leaveRaw(io),
            }
        }

        /// This leaves raw mode and tries to leave the alternate screen.
        /// The state turns normal first, so a crash during it does not run it again.
        /// Each step runs even when one fails, so a hung up terminal passes.
        fn leaveRaw(terminal: *Terminal, io: *IO) void {
            assert(terminal.state == .raw);
            const termios_saved = terminal.state.raw.termios_saved;
            terminal.state = .normal;
            io.cancelSync(terminal.fd);
            // The output not shown yet is a half frame.
            io.discardTerminalOutput(terminal.fd);
            // One nonblocking write can take only some of the bytes, so this is a try.
            _ = io.writeTerminal(terminal.fd, restore_bytes);
            io.writeTermios(terminal.fd, termios_saved);
        }
    };
}

const testing = std.testing;

test "Key.fromBytes" {
    try testing.expectEqual(.quit, Key.fromBytes("q"));
    try testing.expectEqual(.quit, Key.fromBytes("\x03"));
    try testing.expectEqual(.redraw, Key.fromBytes("\x0c"));
}

test "Key.fromBytes when the bytes are not one key" {
    const paste: [key_size_max]u8 = @splat('q');
    for ([_][]const u8{
        "",
        "Q",
        "x",
        // This is Ctrl-Z.
        "\x1a",
        "qq",
        "\x03\x03",
        "\x0c\x0c",
        "q\r",
        "\x1bq",
        // This is the up arrow.
        "\x1b[A",
        &paste,
    }) |bytes| {
        try testing.expectEqual(null, Key.fromBytes(bytes));
    }
}

test "Action.fromEvent" {
    const cases = [_]struct { event: Event, action: Action }{
        .{ .event = .{ .foreground = true }, .action = .redraw },
        .{ .event = .{ .foreground = false }, .action = .not_foreground },
        .{ .event = .{ .foreground = null }, .action = .terminal_lost },
        .{ .event = .quit, .action = .quit },
        .{ .event = .lost, .action = .terminal_lost },
        .{ .event = .resize, .action = .redraw },
    };
    for (cases) |case| try testing.expectEqual(case.action, Action.fromEvent(case.event));
}
