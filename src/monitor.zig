//! This holds the monitor, which ticks at each deadline and waits in between.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const json = @import("json.zig");
const receive_count_max = @import("connection.zig").receive_count_max;
const Completion = @import("io.zig").Completion;
const ConnectionType = @import("connection.zig").ConnectionType;
const History = @import("history.zig").History;
const Report = @import("report.zig").Report;
const SamplerType = @import("sampler.zig").SamplerType;
const UserData = @import("io.zig").UserData;

/// This is one try for each completion between two deadlines.
/// The socket's one operation is a connect, a send and up to `receive_count_max` receives.
const wait_count_max = constants.operation_count_max + 1 + receive_count_max;

const line_user_data: UserData = .{ .operation = .line_write };

pub const Exit = enum { line_written, write_failed };

/// This makes the monitor for one IO, like `io_linux.IO` or `io_simulated.IO`.
pub fn MonitorType(comptime IO: type) type {
    return struct {
        const Monitor = @This();
        const Sampler = SamplerType(IO);
        const Connection = ConnectionType(IO);

        io: IO,
        sampler: Sampler,
        connection: Connection,
        history: History,
        /// This is the last deadline that a wait saw pass, a whole number of ticks after the first.
        deadline_ms: u64,
        line: Line,
        line_buffer: [json.json_size_max]u8,

        /// This is the JSON line, written once the history is full.
        const Line = union(enum) {
            empty,
            /// These are the bytes of `line_buffer` not written yet.
            writing: []const u8,
            /// This line was written, or its write failed.
            finished,
        };

        /// This fills the monitor in place, as the sampler and the connection point into it.
        pub fn init(monitor: *Monitor, io: IO, port: u16) void {
            monitor.* = .{
                .io = io,
                .sampler = undefined,
                .connection = undefined,
                .history = .empty,
                .deadline_ms = undefined,
                .line = .empty,
                .line_buffer = undefined,
            };
            monitor.sampler.init(&monitor.io);
            monitor.connection.init(port);
            monitor.deadline_ms = monitor.io.readClockMs();
        }

        /// This closes every file and the socket, after the caller took every completion.
        /// Only the tests and the simulator call it, as the program exits without it.
        pub fn deinit(monitor: *Monitor) void {
            assert(monitor.line != .writing);
            monitor.sampler.deinit(&monitor.io);
            monitor.connection.deinit(&monitor.io);
            monitor.io.deinit();
            monitor.* = undefined;
        }

        /// This samples the machine, takes the node's response and sends the next request.
        /// Once the history is full, it queues the line.
        /// It returns an exit when the line's write ended after the last wait.
        pub fn tick(monitor: *Monitor) ?Exit {
            const io = &monitor.io;
            const time_ms = io.readClockMs();
            assert(time_ms >= monitor.deadline_ms);
            const response = monitor.connection.take(time_ms);
            monitor.sampler.queue(io);
            monitor.connection.queue(io, time_ms);
            io.submit();
            // The kernel usually reads a machine file in the submit, so this drain takes it.
            const exit = monitor.drain();
            const sample = monitor.sampler.sample(time_ms);
            monitor.history.push(&sample, .{ .response = if (response) |*value| value else null });
            const is_full = monitor.history.sample_count == constants.sample_count_max;
            if (monitor.line == .empty and is_full) {
                const report: Report = .fromHistory(&monitor.history);
                monitor.queueLine(json.write(&monitor.line_buffer, &report));
            }
            return exit;
        }

        fn queueLine(monitor: *Monitor, rest: []const u8) void {
            assert(rest.len > 0);
            monitor.line = .{ .writing = rest };
            monitor.io.queueWrite(line_user_data, std.posix.STDOUT_FILENO, rest);
        }

        /// This takes completions until the next deadline.
        /// It returns early with an exit when the line's write ends.
        pub fn wait(monitor: *Monitor) ?Exit {
            const io = &monitor.io;
            for (0..wait_count_max) |_| {
                const time_ms = io.readClockMs();
                assert(time_ms >= monitor.deadline_ms);
                const elapsed_ms = time_ms - monitor.deadline_ms;
                if (elapsed_ms >= constants.tick_ms) {
                    monitor.deadline_ms = time_ms - elapsed_ms % constants.tick_ms;
                    return null;
                }
                io.submitAndWait(constants.tick_ms - elapsed_ms);
                if (monitor.drain()) |exit| return exit;
            }
            // The tries ran out, so the deadline stays for the next wait.
            return null;
        }

        /// This takes every ready completion.
        fn drain(monitor: *Monitor) ?Exit {
            var exit: ?Exit = null;
            // A new operation runs only after the next submit, so the last try finds none.
            for (0..constants.operation_count_max + 1) |_| {
                const completion = monitor.io.take() orelse return exit;
                switch (completion.user_data.operation) {
                    .file_read, .inotify_read => monitor.sampler.complete(&monitor.io, completion),
                    .socket => monitor.connection.complete(&monitor.io, completion),
                    .line_write => {
                        assert(exit == null);
                        exit = monitor.completeLine(completion);
                    },
                    // The monitor queues no signalfd or terminal operation.
                    .signalfd_read, .terminal_read, .frame_write => unreachable,
                }
            }
            unreachable;
        }

        /// This writes the rest when an almost full pipe takes only part of the line.
        fn completeLine(monitor: *Monitor, completion: Completion) ?Exit {
            assert(std.meta.eql(completion.user_data, line_user_data));
            const rest = monitor.line.writing;
            // A result of 0 fails like an errno, as its rest would be written forever.
            if (completion.result <= 0) {
                monitor.line = .finished;
                return .write_failed;
            }
            const size: usize = @intCast(completion.result);
            assert(size <= rest.len);
            if (size == rest.len) {
                monitor.line = .finished;
                return .line_written;
            }
            monitor.queueLine(rest[size..]);
            return null;
        }
    };
}
