//! This keeps one connection to the node's metrics server and reads one response each tick.
//! At most one operation is in flight, so the state says which one.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const metrics = @import("metrics.zig");
const stdx = @import("stdx.zig");
const Address = @import("io.zig").Address;
const Completion = @import("io.zig").Completion;
const UserData = @import("io.zig").UserData;

/// This is the most pieces of a response, as 1 KiB pieces fill the largest one exactly.
/// More pieces mean a flood, so the connection closes.
pub const receive_count_max = 256;

comptime {
    assert(receive_count_max * stdx.KiB == constants.response_size_max);
}

/// This is the oldest response a tick uses, counted from its request.
/// An old response holds an old uptime, which looks like an uptime lag.
/// The response before is at least a tick old, so the lag is at most this age less a tick.
/// That stays under `uptime_lag_ms_max`, so History sees no false restart.
const response_age_ms_max = 3 * constants.tick_ms;

comptime {
    assert(response_age_ms_max - constants.tick_ms < constants.uptime_lag_ms_max);
}

/// This is what actix-web needs: the path, and a `Host` with the port, as HTTP/1.1 requires.
/// Without `Accept` the node answers in text (`wants_protobuf`, `monad-node/src/metrics.rs`).
const request_format = "GET /metrics HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\n\r\n";

const request_size_max = std.fmt.comptimePrint(request_format, .{std.math.maxInt(u16)}).len;

const user_data: UserData = .{ .operation = .socket };

/// This makes the connection for one IO, like `io_linux.IO` or `io_simulated.IO`.
pub fn ConnectionType(comptime IO: type) type {
    return struct {
        const Connection = @This();

        /// This is what the socket is doing.
        /// Its file number is a plain socket, never in the ring's file table.
        /// In `connecting`, `sending`, `receiving` and `closing`, one operation is in flight.
        pub const State = union(enum) {
            /// This has no socket until the next `queue` makes one.
            closed,
            /// This holds the socket with no operation in flight.
            idle: i32,
            connecting: i32,
            sending: i32,
            receiving: Receiving,
            /// This is a socket that was too slow, closed when its cancelled operation completes.
            closing: i32,

            pub const Receiving = struct { fd: i32, size: u32, piece_count: u32 };
        };

        state: State,
        /// This is the time of the last `queue`, the only request a response can answer.
        started_ms: u64,
        /// This is a whole response that `take` has not taken, only in `idle`.
        response: ?metrics.Response,
        /// This lives here, as the kernel reads it until the connect completes.
        address: Address,
        /// This holds the request, written once by `init`, as the port is known only then.
        request_buffer: [request_size_max]u8,
        request_size: u32,
        response_buffer: [constants.response_size_max]u8,

        comptime {
            assert(@sizeOf(Connection) == 262536);
        }

        /// This fills the connection in place, as it holds its own buffers.
        pub fn init(connection: *Connection, port: u16) void {
            assert(port > 0);
            connection.* = .{
                .state = .closed,
                .started_ms = 0,
                .response = null,
                .address = .{
                    .port = std.mem.nativeToBig(u16, port),
                    // This is `127.0.0.1`.
                    .addr = std.mem.nativeToBig(u32, 0x7f000001),
                },
                .request_buffer = undefined,
                .request_size = 0,
                .response_buffer = undefined,
            };
            // The print cannot fail, as `request_size_max` fits the largest port.
            const request =
                std.fmt.bufPrint(&connection.request_buffer, request_format, .{port}) catch
                    unreachable;
            connection.request_size = @intCast(request.len);
        }

        /// This closes an idle socket for the tests, as the program exits without it.
        pub fn deinit(connection: *Connection, io: *IO) void {
            switch (connection.state) {
                .closed => {},
                .idle => |fd| io.close(fd),
                // The caller took every completion.
                .connecting, .sending, .receiving, .closing => unreachable,
            }
            connection.* = undefined;
        }

        /// This returns the last tick's response, or `null` if it is missing, bad, or too old.
        pub fn take(connection: *Connection, time_ms: u64) ?metrics.Response {
            assert(time_ms >= connection.started_ms);
            const response = connection.response orelse return null;
            assert(connection.state == .idle);
            connection.response = null;
            if (time_ms - connection.started_ms > response_age_ms_max) return null;
            return response;
        }

        /// This queues the next request, or cancels a late one still in flight.
        pub fn queue(connection: *Connection, io: *IO, time_ms: u64) void {
            assert(connection.response == null);
            assert(time_ms >= connection.started_ms);
            connection.started_ms = time_ms;
            switch (connection.state) {
                .closed => {
                    // Without a socket this tick gives no value, and the next tick tries again.
                    const fd = io.openSocket() orelse return;
                    io.queueConnect(user_data, fd, &connection.address);
                    connection.state = .{ .connecting = fd };
                },
                .idle => |fd| connection.queueRequest(io, fd),
                // `closing` cancels again, as the kernel may not have taken the operation before.
                .connecting, .sending, .closing => |fd| connection.cancel(io, fd),
                .receiving => |receiving| connection.cancel(io, receiving.fd),
            }
        }

        /// This takes the one operation's completion, and a failure closes the socket.
        pub fn complete(connection: *Connection, io: *IO, completion: Completion) void {
            assert(std.meta.eql(completion.user_data, user_data));
            const result = completion.result;
            switch (connection.state) {
                // A completion needs an operation in flight.
                .closed, .idle => unreachable,
                .closing => |fd| connection.close(io, fd),
                .connecting => |fd| {
                    if (result != 0) return connection.close(io, fd);
                    connection.queueRequest(io, fd);
                },
                .sending => |fd| {
                    // A short send closes the socket, as the rest is not sent again.
                    if (result != connection.request_size) return connection.close(io, fd);
                    io.queueReceive(user_data, fd, &connection.response_buffer);
                    connection.state = .{ .receiving = .{ .fd = fd, .size = 0, .piece_count = 0 } };
                },
                .receiving => |*receiving| connection.completeReceive(io, receiving, result),
            }
        }

        /// This adds a piece to the response, and receives again until the response is whole.
        fn completeReceive(
            connection: *Connection,
            io: *IO,
            receiving: *State.Receiving,
            result: i32,
        ) void {
            const fd = receiving.fd;
            // A negative result is an errno, and 0 means the server closed.
            if (result <= 0) return connection.close(io, fd);
            receiving.size += @intCast(result);
            receiving.piece_count += 1;
            assert(receiving.size <= connection.response_buffer.len);
            assert(receiving.piece_count <= receive_count_max);
            switch (metrics.parse(connection.response_buffer[0..receiving.size])) {
                .complete => |response| {
                    connection.response = response;
                    connection.state = .{ .idle = fd };
                },
                .invalid => connection.close(io, fd),
                .incomplete => {
                    if (receiving.piece_count == receive_count_max) return connection.close(io, fd);
                    // `parse` rejects a full buffer, so a byte is still free.
                    assert(receiving.size < connection.response_buffer.len);
                    io.queueReceive(user_data, fd, connection.response_buffer[receiving.size..]);
                },
            }
        }

        fn queueRequest(connection: *Connection, io: *IO, fd: i32) void {
            io.queueSend(user_data, fd, connection.request_buffer[0..connection.request_size]);
            connection.state = .{ .sending = fd };
        }

        /// This cancels the socket's one operation, and its completion closes the socket.
        fn cancel(connection: *Connection, io: *IO, fd: i32) void {
            io.cancelSync(fd);
            connection.state = .{ .closing = fd };
        }

        /// This closes a socket with no operation in flight.
        fn close(connection: *Connection, io: *IO, fd: i32) void {
            io.close(fd);
            connection.state = .closed;
        }
    };
}
