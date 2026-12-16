//! This file is a fake kernel for tests, with the same functions as `io_linux.zig`.
//! It reads files from a table that the test owns and changes between calls.
//! Its `readCpuid` reads leaves from another table that the test owns.
//! Its inotify reports the folders made in the table.
//! Its one socket talks to a fake server that the test sets.
//! Its standard output goes to a writer that the test sets.
//! Its terminal is a struct that the test sets.
//! Its signalfd reads the signals that the test sends.
//! Its faults and clock come from one seed, so a run repeats exactly.

const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const constants = @import("constants.zig");
const submission_entry_count = constants.submission_entry_count;
const UserData = @import("io.zig").UserData;
const Operation = @import("io.zig").Operation;
const Address = @import("io.zig").Address;
const Completion = @import("io.zig").Completion;
const CpuidRegisters = @import("io.zig").CpuidRegisters;
const DeviceNumber = @import("io.zig").DeviceNumber;
const Dimensions = @import("io.zig").Dimensions;
const findDifferentFunction = @import("io.zig").findDifferentFunction;
const io_linux = @import("io_linux.zig");

comptime {
    if (findDifferentFunction(io_linux.IO, IO)) |name| {
        @compileError("io_simulated.IO and io_linux.IO differ in " ++ name);
    }
}

/// This is the most rows a file table holds.
/// A replaced file keeps its row.
const row_count_max = 256;

/// This is the most rows a CPUID table holds.
/// The program reads leaf 1, leaf 0x80000000 and the 3 brand leaves.
const cpuid_leaf_count_max = 5;

/// This is the most files open at once.
const open_file_count_max = 256;

comptime {
    assert(row_count_max >= constants.file_count_max);
    // The program opens each file, the inotify instance, the socket, the terminal and the signalfd.
    assert(open_file_count_max >= constants.file_count_max + 4);
}

/// This is the lowest file number.
/// Numbers 0 to 2 are standard input, output and error.
const fd_min = 3;

/// This is the latest start of the clock.
/// A real clock can start anywhere above 0.
/// A year keeps every deadline far from overflow.
const clock_start_ms_max = 365 * std.time.ms_per_day;

/// This is the result of a ring read of a file that is gone or replaced.
/// A removed sysfs file reads `-ENODEV` (`fs/kernfs/file.c`).
const result_gone = -@as(i32, @backingInt(linux.E.NODEV));

/// This is the result of an inotify read whose buffer cannot hold the oldest event
/// (`get_one_event` in `fs/notify/inotify/inotify_user.c`).
/// A signalfd read gives it for a buffer under one record (`signalfd_read` in `fs/signalfd.c`).
const result_too_small = -@as(i32, @backingInt(linux.E.INVAL));

/// This is the result of a connect that the server refuses.
const result_refused = -@as(i32, @backingInt(linux.E.CONNREFUSED));

/// This is the result of the first send or receive after a reset (`net/ipv4/tcp_input.c`).
const result_reset = -@as(i32, @backingInt(linux.E.CONNRESET));

/// This is the result of a request that `cancelSync` ended.
pub const result_canceled = -@as(i32, @backingInt(linux.E.CANCELED));

/// This is the result of a write to a full disk (`man 2 write`).
const result_no_space = -@as(i32, @backingInt(linux.E.NOSPC));

/// This is the result of a terminal read in the background with `SIGTTIN` blocked
/// (`__tty_check_change` in `drivers/tty/tty_jobctrl.c`).
/// A terminal write gives it after a hang up (`hung_up_tty_write` in `drivers/tty/tty_io.c`).
const result_io_error = -@as(i32, @backingInt(linux.E.IO));

/// This is the result of a ring write to the terminal that a signal stops before any byte
/// (`n_tty_write` in `drivers/tty/n_tty.c`, `io_rw_done` in `io_uring/rw.c`).
const result_interrupted = -@as(i32, @backingInt(linux.E.INTR));

/// This is the result of a terminal read or write that `terminal_again` ends.
const result_again = -@as(i32, @backingInt(linux.E.AGAIN));

/// This is like `fs.inotify.max_queued_events` (`fs/notify/inotify/inotify_user.c`).
/// A small limit lets a short test fill the queue.
pub const inotify_event_count_max = 4;

/// This is the size of one signalfd record.
const signal_record_size = @sizeOf(linux.signalfd_siginfo);

comptime {
    // Linux checks the same size (`signalfd_copyinfo` in `fs/signalfd.c`).
    assert(signal_record_size == 128);
}

/// This fills a buffer from its queueing until its read is done.
/// A value made from bytes the read did not write shows this byte.
const junk = 0xaa;

/// This is the most bytes one read or receive copies.
/// It is `MAX_RW_COUNT` with 4 KiB pages.
/// Linux cuts every read to it (`include/linux/fs.h`, `lib/iov_iter.c`).
const read_size_max = (1 << 31) - 4096;

/// This is one file of the fake world.
pub const FakeFile = struct {
    /// This path's bytes must stay the same for the life of the IO.
    path: []const u8,
    /// This is `null` while the file does not exist.
    contents: ?[]const u8,
    /// This counts the times the file was removed and made again at the same path.
    /// A file opened before a replacement fails to read.
    replace_count: u32 = 0,
    /// This is the number of a block device, like the node `/dev/triedb`.
    device_number: ?DeviceNumber = null,
};

/// This is one leaf of the fake CPU.
pub const FakeCpuidLeaf = struct { leaf: u32, registers: CpuidRegisters };

/// This is the server that the socket connects to.
/// It is copied when the kernel takes a connect, so a change applies to the next connection.
pub const FakeServer = struct {
    /// This is the port the server listens on, so a connect to another port is refused.
    port: u16 = 9143,
    connect: Connect = .accept,
    /// These bytes are the reply to each send.
    /// The bytes need not be HTTP.
    /// A server with no bytes never replies.
    response: []const u8 = "",
    /// This is the most bytes one receive gives.
    /// By default a receive gives every byte that fits.
    piece_size_max: u32 = std.math.maxInt(u32),
    /// This ends the connection once the server sent `size` bytes in all.
    end: ?End = null,

    /// This is what the server does with a connect.
    /// A server whose queue is full lets the connect wait.
    const Connect = enum { accept, refuse, hang };

    /// This is how and when the server ends the connection.
    /// The end arrives with the last bytes.
    /// After a close, a send still goes.
    /// Then a receive gives 0.
    /// After a reset, the next send or receive gives `ECONNRESET`.
    pub const End = struct { size: u64, reset: bool };
};

/// This is the controlling terminal.
/// A test may change it between calls.
pub const FakeTerminal = struct {
    dimensions: Dimensions = .{ .row_count = 24, .column_count = 80 },
    /// This is `false` while another process group is in the foreground.
    is_foreground: bool = true,
    termios: linux.termios = std.mem.zeroes(linux.termios),
    /// These are the typed bytes that no read took yet, which the test owns.
    input: []const u8 = "",
    /// This takes the bytes written to the terminal, through a writer that the test owns.
    output: ?*std.Io.Writer = null,
    /// This makes every call on the terminal fail, as after a hang up.
    /// A ring read gives 0 bytes instead.
    is_hung_up: bool = false,
    /// This hangs up the terminal once this many calls that read or change it have worked.
    call_count_before_hang_up: ?u32 = null,
    /// This records the calls that change the terminal, oldest first, in a list the test owns.
    calls: ?*std.ArrayList(TerminalCall) = null,
};

/// This is a call that changes the terminal, named after its function.
pub const TerminalCall = enum {
    cancel_sync,
    discard_terminal_output,
    write_terminal,
    write_termios,
};

/// This is the chance of a fault, as a fraction.
pub const Chance = struct {
    numerator: u32,
    denominator: u32,

    pub const never: Chance = .{ .numerator = 0, .denominator = 1 };
    pub const always: Chance = .{ .numerator = 1, .denominator = 1 };
};

/// These are the seed and the chance of each fault.
/// Each chance is drawn anew at each event it names, such as each read.
/// No fault changes the bytes a read copies.
pub const Options = struct {
    seed: u64,
    /// This makes `openInotify` fail.
    /// An `open` still works.
    inotify_open_fail: bool = false,
    /// This makes `openSignalfd` fail.
    signalfd_open_fail: bool = false,
    /// This makes `openSocket` fail, like a process with no file number left.
    socket_fail: Chance = .never,
    /// This makes a read done 1 ms to 2 ticks after the kernel takes it, like a read that waits.
    /// It does not delay an inotify read, a signalfd read or a terminal read.
    read_slow: Chance = .never,
    /// This makes a connect done 1 ms to 2 ticks after the kernel takes it, like a busy machine.
    /// It does not delay a connect to a server that hangs.
    connect_slow: Chance = .never,
    /// This makes the reply to a send arrive 1 ms to 2 ticks later, like a busy server.
    reply_slow: Chance = .never,
    /// This makes a submit pass only the first queued requests, like when Linux has no memory.
    submit_partial: Chance = .never,
    /// This ends a wait before its time, like a signal.
    wait_early: Chance = .never,
    /// This ends a wait 1 ms after its time.
    wait_late: Chance = .never,
    /// This makes a wait 1 tick to 10 s longer, like a stopped process or a busy machine.
    clock_jump: Chance = .never,
    /// This posts the completions that a `submitAndWait` call makes ready in random order.
    completion_shuffle: Chance = .never,
    /// This makes a write take only some of its bytes, like an almost full pipe or terminal.
    write_short: Chance = .never,
    /// This makes a write fail, like on a full disk or terminal.
    /// On the terminal it gives `-EINTR`, as a full terminal makes a write wait, not fail.
    write_fail: Chance = .never,
    /// This makes a terminal write done 1 ms to 2 ticks later, like a full terminal.
    /// It does not delay a write to standard output.
    terminal_write_slow: Chance = .never,
    /// This makes a terminal read with no byte to take, or a terminal write, end with `-EAGAIN`.
    /// A worker can return `EAGAIN` when the ring stops polling (`io_uring/poll.c`).
    terminal_again: Chance = .never,
};

/// This is what an open file number points to.
const OpenFile = union(enum) {
    /// This is a file of the table.
    file: struct {
        row: u32,
        /// This is the file's `replace_count` when it was opened.
        replace_count: u32,
    },
    /// This marks the one inotify instance, whose state is in `IO.inotify`.
    inotify,
    /// This marks the one socket, whose state is in `IO.socket`.
    socket,
    /// This marks standard output, which has no number in `open_files`.
    stdout,
    /// This is the terminal, whose state is in `IO.terminal`.
    terminal,
    /// This marks the one signalfd, whose set is in `IO.signalfd_mask`.
    signalfd,
};

/// This is the one inotify instance.
/// It treats each row directly in the watched folder as a folder.
const Inotify = struct {
    /// This is the row of the watched folder.
    row: u32,
    /// These are the names of the events not read yet, oldest first.
    /// Linux copies a name when it queues the event (`fs/notify/inotify/inotify_fsnotify.c`).
    /// An empty name is the `IN_Q_OVERFLOW` event.
    /// The extra slot holds it when the queue is full.
    events: [inotify_event_count_max + 1][]const u8,
    event_count: u32,
    /// This is each row's `replace_count` when the instance last saw it.
    /// It is `null` when the row was missing.
    replace_counts_seen: [row_count_max]?u32,

    /// This queues the event of a made folder.
    /// A full queue gets one overflow event (`fs/notify/notification.c`).
    /// Below the limit, an event equal to the last one merges with it
    /// (`fs/notify/inotify/inotify_fsnotify.c`).
    fn insert(inotify: *Inotify, name: []const u8) void {
        assert(name.len > 0);
        // This is `NAME_MAX` (`include/uapi/linux/limits.h`).
        assert(name.len <= 255);
        const events = inotify.events[0..inotify.event_count];
        if (events.len >= inotify_event_count_max) {
            for (events) |event| {
                if (event.len == 0) return;
            }
            assert(events.len == inotify_event_count_max);
            inotify.events[events.len] = "";
        } else {
            if (events.len > 0 and std.mem.eql(u8, events[events.len - 1], name)) return;
            inotify.events[events.len] = name;
        }
        inotify.event_count += 1;
    }

    /// This drains whole events into the buffer, oldest first.
    /// It returns the size, or `result_too_small` when the oldest event does not fit.
    fn read(inotify: *Inotify, buffer: []u8) i32 {
        const events = inotify.events[0..inotify.event_count];
        assert(events.len > 0);
        const header_size = @sizeOf(linux.inotify_event);
        var size: usize = 0;
        var event_read_count: u32 = 0;
        for (events) |name| {
            // Linux pads a name and its zero to a multiple of the header size
            // (`round_event_name_len` in `fs/notify/inotify/inotify_user.c`).
            const name_size = if (name.len == 0)
                0
            else
                std.mem.alignForward(usize, name.len + 1, header_size);
            if (size + header_size + name_size > buffer.len) break;
            // The first watch of an instance gets number 1 (`fs/notify/inotify/inotify_user.c`).
            // The overflow event has no watch (`fs/notify/inotify/inotify_user.c`).
            const event: linux.inotify_event = .{
                .wd = if (name.len == 0) -1 else 1,
                .mask = if (name.len == 0)
                    linux.IN.Q_OVERFLOW
                else
                    linux.IN.CREATE | linux.IN.ISDIR,
                .cookie = 0,
                // The padded name is at most 256 bytes.
                .len = @intCast(name_size),
            };
            @memcpy(buffer[size..][0..header_size], std.mem.asBytes(&event));
            const name_field = buffer[size + header_size ..][0..name_size];
            @memcpy(name_field[0..name.len], name);
            @memset(name_field[name.len..], 0);
            size += header_size + name_size;
            event_read_count += 1;
        }
        if (event_read_count == 0) return result_too_small;
        @memmove(events[0 .. events.len - event_read_count], events[event_read_count..]);
        inotify.event_count -= event_read_count;
        // At most 5 events of at most 272 bytes each fit in an `i32`.
        assert(size <= std.math.maxInt(i32));
        return @intCast(size);
    }
};

/// This is one request from its queueing until its completion is taken.
const Request = struct {
    user_data: UserData,
    fd: i32,
    kind: Kind,
    /// This is set when the kernel takes the request, as Linux looks up `fd` then
    /// (`io_assign_file` in `io_uring/io_uring.c`).
    open_file: OpenFile,
    /// This is the time a file read, a connect or a terminal write is done.
    /// For a receive, it is the time its bytes arrive.
    /// For a terminal read that ends at once, it is the time of the submit.
    /// It is set when the kernel takes the request.
    /// Without a clock deadline, it is the largest time.
    ready_ms: u64,
    /// This is set when the request is done.
    result: i32,

    /// This is what the request does, with the bytes it uses.
    const Kind = union(enum) {
        read: []u8,
        connect: *const Address,
        send: []const u8,
        receive: []u8,
        write: []const u8,
    };
};

/// This is the one socket and its connection to the fake server.
const Socket = struct {
    /// This is the server as it was when the kernel took the connect, or `null` before.
    server: ?FakeServer,
    /// This counts the bytes the server sent in its replies.
    replied_size: u64,
    /// This counts the bytes that receives gave.
    received_size: u64,
    /// This is the time the last reply arrives.
    arrival_ms: u64,
    /// This is set when a send or a receive reported the server's end.
    /// The program closes the socket then.
    is_end_reported: bool,

    /// This says if the server's end arrived.
    fn isEnded(socket: *const Socket, clock_ms: u64) bool {
        const end = socket.server.?.end orelse return false;
        return socket.replied_size == end.size and clock_ms >= socket.arrival_ms;
    }

    /// This returns the result of a send of `size` bytes.
    /// Its reply arrives at `arrival_ms`.
    /// A send is always whole.
    fn send(socket: *Socket, size: i32, clock_ms: u64, arrival_ms: u64) i32 {
        assert(size > 0);
        assert(arrival_ms >= clock_ms);
        // The program receives the whole reply before it sends again.
        assert(socket.received_size == socket.replied_size);
        const server = socket.server.?;
        if (socket.isEnded(clock_ms)) {
            if (!server.end.?.reset) return size;
            socket.is_end_reported = true;
            return result_reset;
        }
        var reply_size: u64 = server.response.len;
        if (server.end) |end| reply_size = @min(reply_size, end.size - socket.replied_size);
        socket.replied_size += reply_size;
        socket.arrival_ms = arrival_ms;
        return size;
    }

    /// This returns the result of a receive, or `null` while it waits.
    /// It copies the arrived bytes that no receive gave yet.
    fn receive(socket: *Socket, buffer: []u8, clock_ms: u64) ?i32 {
        const server = socket.server.?;
        // A piece of 0 bytes would read as the server's close.
        assert(server.piece_size_max > 0);
        const is_arrived = clock_ms >= socket.arrival_ms;
        const waiting_size = if (is_arrived) socket.replied_size - socket.received_size else 0;
        if (waiting_size == 0) {
            if (!socket.isEnded(clock_ms)) return null;
            socket.is_end_reported = true;
            return if (server.end.?.reset) result_reset else 0;
        }
        const size = @min(buffer.len, waiting_size, server.piece_size_max, read_size_max);
        // A reply starts at offset 0 of `response`.
        // The `send` call asserts that the last reply was received.
        const start = socket.received_size % server.response.len;
        assert(start + size <= server.response.len);
        @memcpy(buffer[0..size], server.response[start..][0..size]);
        socket.received_size += size;
        comptime assert(read_size_max <= std.math.maxInt(i32));
        return @intCast(size);
    }
};

/// This is the range `[start, end)` of a pending request's bytes.
/// The bytes must stay in place until the completion is taken.
const Span = struct {
    start: usize,
    end: usize,

    fn fromRequest(request: *const Request) Span {
        const bytes: []const u8 = switch (request.kind) {
            .read, .receive => |buffer| buffer,
            .connect => |address| std.mem.asBytes(address),
            .send, .write => |buffer| buffer,
        };
        assert(bytes.len > 0);
        return .{ .start = @intFromPtr(bytes.ptr), .end = @intFromPtr(bytes.ptr) + bytes.len };
    }
};

/// This returns the index where the span goes in the sorted spans, or `null` on an overlap.
/// The spans are sorted by start address and never overlap.
/// So only the two neighbors of that index can overlap the span.
fn findSpanInsertIndex(spans: []const Span, span: Span) ?usize {
    assert(span.start < span.end);
    const index = std.sort.partitionPoint(Span, spans, span.start, isSpanStartBelow);
    if (index > 0 and span.start < spans[index - 1].end) return null;
    if (index < spans.len and spans[index].start < span.end) return null;
    return index;
}

fn isSpanStartBelow(start: usize, span: Span) bool {
    return span.start < start;
}

/// This is the fake kernel.
pub const IO = struct {
    files: []const FakeFile,
    /// This is empty after `init`, like a CPU that is not x86_64.
    /// A test may set it to a table that it owns.
    cpuid_leaves: []const FakeCpuidLeaf,
    options: Options,
    generator: std.Random.DefaultPrng,
    clock_ms: u64,
    open_files: [open_file_count_max]?OpenFile,
    /// This is `null` while no socket is open.
    socket: ?Socket,
    /// This is the server that the next connect finds.
    /// A test may change it between calls.
    server: FakeServer,
    /// These are the pending requests in three groups: done, then running, then queued.
    requests: [submission_entry_count]Request,
    /// This marks the operation and slot of each pending request, in any generation.
    /// The `queue` call asserts that a slot is below `submission_entry_count`.
    slots_pending: std.enums.EnumArray(Operation, [submission_entry_count]bool),
    /// These are the ranges of the pending requests' bytes, sorted by start address.
    spans: [submission_entry_count]Span,
    /// This counts the done requests whose completion is not taken.
    completed_count: u32,
    /// This counts the requests the kernel took that are not done.
    running_count: u32,
    /// This counts the requests the kernel has not taken.
    queued_count: u32,
    /// This is `null` while no inotify instance is open.
    inotify: ?Inotify,
    /// This takes the bytes of standard output, through a writer that the test owns.
    stdout: ?*std.Io.Writer,
    /// This is `null` while the process has no terminal.
    /// A test may set it.
    terminal: ?FakeTerminal,
    /// These are the signals sent and not read yet.
    /// A test may add a signal that is in the set of the open signalfd.
    signals_pending: linux.sigset_t,
    /// This is `null` while no signalfd is open.
    signalfd_mask: ?linux.sigset_t,

    /// This makes a fake kernel over a file table that the test owns.
    pub fn init(files: []const FakeFile, options: Options) IO {
        assert(files.len <= row_count_max);
        // Each path names one row, so `open` cannot miss a later one.
        for (files, 0..) |file, index| {
            for (files[index + 1 ..]) |other| assert(!std.mem.eql(u8, file.path, other.path));
        }
        var generator: std.Random.DefaultPrng = .init(options.seed);
        const clock_ms = generator.random().intRangeAtMost(u64, 1, clock_start_ms_max);
        return .{
            .files = files,
            .cpuid_leaves = &.{},
            .options = options,
            .generator = generator,
            .clock_ms = clock_ms,
            .open_files = @splat(null),
            .socket = null,
            .server = .{},
            .requests = undefined,
            .slots_pending = .initFill(@splat(false)),
            .spans = undefined,
            .completed_count = 0,
            .running_count = 0,
            .queued_count = 0,
            .inotify = null,
            .stdout = null,
            .terminal = null,
            .signals_pending = linux.sigemptyset(),
            .signalfd_mask = null,
        };
    }

    /// This checks that every file and the socket are closed.
    /// An inotify instance, a signalfd and the terminal may each stay open while one read runs.
    /// Linux cancels such a read when it tears down the ring (`io_uring/io_uring.c`).
    pub fn deinit(io: *IO) void {
        var is_terminal_open = false;
        for (io.open_files) |open_file| switch (open_file orelse continue) {
            .inotify, .signalfd => {},
            .terminal => is_terminal_open = true,
            // Standard output has no number in `open_files`.
            .file, .socket, .stdout => unreachable,
        };
        if (io.inotify == null and io.signalfd_mask == null and !is_terminal_open) return;
        assert(io.completed_count == 0);
        assert(io.queued_count == 0);
        var inotify_read_count: u32 = 0;
        var signalfd_read_count: u32 = 0;
        var terminal_read_count: u32 = 0;
        for (io.requests[0..io.running_count]) |running| switch (running.open_file) {
            .inotify => inotify_read_count += 1,
            .signalfd => signalfd_read_count += 1,
            .terminal => {
                // Only a read can still run, as each test ends its terminal writes.
                assert(running.kind == .read);
                terminal_read_count += 1;
            },
            // Every file and the socket are closed.
            // A write to standard output is done at once.
            .file, .socket, .stdout => unreachable,
        };
        assert(inotify_read_count == @intFromBool(io.inotify != null));
        assert(signalfd_read_count == @intFromBool(io.signalfd_mask != null));
        assert(terminal_read_count == @intFromBool(is_terminal_open));
    }

    /// This queues a read and fills its buffer with `junk`.
    pub fn queueRead(io: *IO, user_data: UserData, fd: i32, buffer: []u8) void {
        assert(buffer.len > 0);
        assert(buffer.len <= std.math.maxInt(u32));
        const open_file = io.getOpenFile(fd).*;
        assert(open_file != .socket and open_file != .stdout);
        @memset(buffer, junk);
        io.queue(user_data, fd, .{ .read = buffer });
    }

    /// This queues a connect of the socket.
    /// The kernel reads `IO.server` when it takes the connect.
    pub fn queueConnect(io: *IO, user_data: UserData, fd: i32, address: *const Address) void {
        assert(address.family == linux.AF.INET);
        assert(std.mem.bigToNative(u32, address.addr) >> 24 == 127);
        assert(io.getOpenFile(fd).* == .socket);
        // A socket connects once.
        assert(io.socket.?.server == null);
        // The socket operation has one slot, so at most one socket request is pending.
        assert(user_data.operation == .socket);
        assert(user_data.slot == 0);
        io.queue(user_data, fd, .{ .connect = address });
    }

    /// This queues a send on the connected socket.
    pub fn queueSend(io: *IO, user_data: UserData, fd: i32, buffer: []const u8) void {
        assert(buffer.len > 0);
        assert(buffer.len <= std.math.maxInt(i32));
        assert(io.getOpenFile(fd).* == .socket);
        assert(io.socket.?.server.?.connect == .accept);
        assert(!io.socket.?.is_end_reported);
        assert(user_data.operation == .socket);
        assert(user_data.slot == 0);
        io.queue(user_data, fd, .{ .send = buffer });
    }

    /// This queues a receive on the connected socket and fills its buffer with `junk`.
    pub fn queueReceive(io: *IO, user_data: UserData, fd: i32, buffer: []u8) void {
        assert(buffer.len > 0);
        assert(buffer.len <= std.math.maxInt(u32));
        assert(io.getOpenFile(fd).* == .socket);
        assert(io.socket.?.server.?.connect == .accept);
        assert(!io.socket.?.is_end_reported);
        assert(user_data.operation == .socket);
        assert(user_data.slot == 0);
        @memset(buffer, junk);
        io.queue(user_data, fd, .{ .receive = buffer });
    }

    /// This queues the line write to standard output or the frame write to the terminal.
    /// The write is done at once, like a write with room in the file, pipe, socket or terminal.
    /// A terminal write waits when `terminal_write_slow` draws.
    pub fn queueWrite(io: *IO, user_data: UserData, fd: i32, buffer: []const u8) void {
        assert(buffer.len > 0);
        assert(buffer.len <= std.math.maxInt(i32));
        if (fd == std.posix.STDOUT_FILENO) {
            assert(io.stdout != null);
            assert(user_data.operation == .line_write);
        } else {
            assert(io.getOpenFile(fd).* == .terminal);
            assert(user_data.operation == .frame_write);
        }
        assert(user_data.slot == 0);
        io.queue(user_data, fd, .{ .write = buffer });
    }

    /// This ends every running request of the socket or the terminal with `-ECANCELED`.
    /// Like Linux, the fake posts those completions before the call returns
    /// (`io_poll_cancel_req` in `io_uring/poll.c`).
    /// A queued request, or a done one, stays as it is.
    pub fn cancelSync(io: *IO, fd: i32) void {
        const open_file = io.getOpenFile(fd).*;
        assert(open_file == .socket or open_file == .terminal);
        if (open_file == .terminal) io.recordTerminalCall(.cancel_sync);
        // This counts the running requests passed over, which stay running.
        var index: u32 = 0;
        for (0..io.running_count) |_| {
            const running = &io.requests[io.completed_count + index];
            if (running.open_file == std.meta.activeTag(open_file)) {
                running.result = result_canceled;
                io.moveDone(index);
            } else {
                index += 1;
            }
        }
        assert(index == io.running_count);
    }

    /// This queues a request of any kind.
    fn queue(io: *IO, user_data: UserData, fd: i32, kind: Request.Kind) void {
        assert(user_data.padding == 0);
        assert(user_data.slot < submission_entry_count);
        // A request counts until its completion is taken, as in `io_linux.zig`.
        const pending_count = io.completed_count + io.running_count + io.queued_count;
        assert(pending_count < submission_entry_count);
        const slot_pending = &io.slots_pending.getPtr(user_data.operation)[user_data.slot];
        // A source is never pending twice, in any generation.
        assert(!slot_pending.*);
        slot_pending.* = true;
        const request: Request = .{
            .user_data = user_data,
            .fd = fd,
            .kind = kind,
            .open_file = undefined,
            .ready_ms = undefined,
            .result = undefined,
        };
        const span: Span = .fromRequest(&request);
        // Two pending requests never share a byte.
        const index = findSpanInsertIndex(io.spans[0..pending_count], span).?;
        @memmove(io.spans[index + 1 .. pending_count + 1], io.spans[index..pending_count]);
        io.spans[index] = span;
        io.requests[pending_count] = request;
        io.queued_count += 1;
    }

    /// This passes the queued requests to the kernel without waiting.
    /// A file read that is not slow is done at once, as a `/proc` read is (`io_uring/rw.c`).
    /// An inotify read is done once its instance has an event.
    /// A signalfd read is done once a signal waits.
    /// A terminal read is done once a byte waits, or at once in the background or after a hang up.
    /// A terminal write that is not slow is done at once.
    /// A connect that is not slow is done at once, unless the server hangs.
    /// The kernel may take none, as `io_linux.zig` allows.
    pub fn submit(io: *IO) void {
        if (io.signalfd_mask) |mask| {
            for (io.signals_pending, mask) |pending, masked| assert(pending & ~masked == 0);
        }
        const random = io.generator.random();
        var taken_count = io.queued_count;
        if (taken_count > 0 and io.drawFault(io.options.submit_partial)) {
            taken_count = random.uintLessThan(u32, taken_count);
        }
        // The first queued requests become the last running ones without a move.
        for (io.requests[io.completed_count + io.running_count ..][0..taken_count]) |*taken| {
            // A queued request of a number that is closed and not opened again is a bug.
            taken.open_file = if (taken.fd == std.posix.STDOUT_FILENO)
                .stdout
            else
                io.getOpenFile(taken.fd).*;
            switch (taken.open_file) {
                .file => taken.ready_ms = io.drawReadyMs(io.options.read_slow),
                .inotify, .signalfd => taken.ready_ms = std.math.maxInt(u64),
                .stdout => taken.ready_ms = io.clock_ms,
                .terminal => taken.ready_ms = switch (taken.kind) {
                    // A read in the background, or one that `terminal_again` ends, is done at once.
                    .read => ready: {
                        if (!io.terminal.?.is_foreground) break :ready io.clock_ms;
                        if (io.drawFault(io.options.terminal_again)) break :ready io.clock_ms;
                        break :ready std.math.maxInt(u64);
                    },
                    .write => io.drawReadyMs(io.options.terminal_write_slow),
                    // A socket request stays on the socket, as its `close` asserts none is queued.
                    .connect, .send, .receive => unreachable,
                },
                .socket => {
                    const socket = &io.socket.?;
                    switch (taken.kind) {
                        // The `queueRead` call asserts that a read never lands on the socket.
                        .read => unreachable,
                        // The `queueWrite` call asserts that a write never lands on the socket.
                        .write => unreachable,
                        .connect => |address| {
                            assert(socket.server == null);
                            socket.server = io.server;
                            const server = &socket.server.?;
                            if (std.mem.bigToNative(u16, address.port) != server.port) {
                                server.connect = .refuse;
                            }
                            taken.ready_ms = switch (server.connect) {
                                .accept, .refuse => io.drawReadyMs(io.options.connect_slow),
                                .hang => std.math.maxInt(u64),
                            };
                        },
                        .send => taken.ready_ms = io.clock_ms,
                        .receive => if (socket.received_size < socket.replied_size) {
                            taken.ready_ms = socket.arrival_ms;
                        } else {
                            const never_ms = std.math.maxInt(u64);
                            assert(socket.isEnded(io.clock_ms) == socket.isEnded(never_ms));
                            taken.ready_ms = never_ms;
                        },
                    }
                },
            }
        }
        io.queued_count -= taken_count;
        io.running_count += taken_count;
        // A new folder can finish a running inotify read.
        io.submitInotifyEvents();
        io.complete();
    }

    /// This submits, then waits for one completion or the timeout.
    /// It does not wait when a completion is ready or the kernel took only some requests.
    pub fn submitAndWait(io: *IO, timeout_ms: u64) void {
        assert(timeout_ms > 0);
        assert(timeout_ms <= constants.tick_ms);
        const completed_count_before = io.completed_count;
        io.submit();
        if (io.queued_count == 0 and io.completed_count == 0) io.wait(timeout_ms);
        if (io.drawFault(io.options.completion_shuffle)) {
            const completed_new = io.requests[completed_count_before..io.completed_count];
            io.generator.random().shuffle(Request, completed_new);
        }
    }

    /// This moves the clock to the first ready request or the timeout.
    /// Then it finishes the ready requests.
    /// Only this and a test move the clock.
    fn wait(io: *IO, timeout_ms: u64) void {
        // No request is done, so the running requests come first.
        assert(io.completed_count == 0);
        const random = io.generator.random();
        var wake_ms = io.clock_ms + timeout_ms;
        for (io.requests[0..io.running_count]) |running| {
            wake_ms = @min(wake_ms, running.ready_ms);
        }
        // The `complete` call left only requests that are not ready.
        assert(wake_ms > io.clock_ms);
        if (io.drawFault(io.options.wait_early)) {
            wake_ms = io.clock_ms + random.uintLessThan(u64, wake_ms - io.clock_ms);
        }
        if (io.drawFault(io.options.wait_late)) wake_ms += 1;
        if (io.drawFault(io.options.clock_jump)) {
            wake_ms += random.intRangeAtMost(u64, constants.tick_ms, 10 * std.time.ms_per_s);
        }
        io.clock_ms = wake_ms;
        io.complete();
    }

    /// This finishes every running request that is ready, in order.
    fn complete(io: *IO) void {
        // This counts the running requests passed over, which are not ready.
        var index: u32 = 0;
        for (0..io.running_count) |_| {
            if (io.completeRequest(&io.requests[io.completed_count + index])) {
                io.moveDone(index);
            } else {
                index += 1;
            }
        }
        assert(index == io.running_count);
    }

    /// This sets the result of a running request that is ready, and returns whether it was.
    fn completeRequest(io: *IO, running: *Request) bool {
        switch (running.open_file) {
            .file => {
                if (running.ready_ms > io.clock_ms) return false;
                const size = io.copy(running.open_file, running.kind.read) orelse {
                    running.result = result_gone;
                    return true;
                };
                // The `copy` call copies at most `read_size_max` bytes, so the size fits.
                running.result = @intCast(size);
            },
            .inotify => {
                // The `close` call asserts that no read of a closed instance runs.
                const inotify = &io.inotify.?;
                if (inotify.event_count == 0) return false;
                running.result = inotify.read(running.kind.read);
            },
            .signalfd => running.result = io.readSignalfd(running.kind.read) orelse return false,
            .stdout => {
                const buffer = running.kind.write;
                running.result = io.completeWrite(io.stdout.?, buffer, result_no_space);
            },
            .terminal => running.result = switch (running.kind) {
                .read => io.completeTerminalRead(running) orelse return false,
                // A hang up wakes a waiting write (`__tty_hangup` in `drivers/tty/tty_io.c`).
                .write => |buffer| if (io.terminal.?.is_hung_up)
                    result_io_error
                else if (running.ready_ms > io.clock_ms)
                    return false
                else if (io.drawFault(io.options.terminal_again))
                    result_again
                else
                    io.completeWrite(io.terminal.?.output.?, buffer, result_interrupted),
                // The `submit` call asserts that a socket request stays on the socket.
                .connect, .send, .receive => unreachable,
            },
            .socket => {
                // The `close` call asserts that no request of a closed socket runs.
                const socket = &io.socket.?;
                switch (running.kind) {
                    // The `queueRead` call asserts that a read never lands on the socket.
                    .read => unreachable,
                    // The `queueWrite` call asserts that a write never lands on the socket.
                    .write => unreachable,
                    .connect => {
                        if (running.ready_ms > io.clock_ms) return false;
                        running.result = switch (socket.server.?.connect) {
                            .accept => 0,
                            .refuse => result_refused,
                            // A connect to a server that hangs is never ready.
                            .hang => unreachable,
                        };
                    },
                    .send => |buffer| {
                        const arrival_ms = io.drawReadyMs(io.options.reply_slow);
                        // The `queueSend` call asserts that the size fits.
                        running.result = socket.send(@intCast(buffer.len), io.clock_ms, arrival_ms);
                    },
                    .receive => |buffer| {
                        running.result = socket.receive(buffer, io.clock_ms) orelse return false;
                    },
                }
            },
        }
        return true;
    }

    /// This moves the running request at `index` to the end of the done ones.
    /// The running requests before it keep their order.
    fn moveDone(io: *IO, index: u32) void {
        assert(index < io.running_count);
        const moved = io.requests[io.completed_count..][0 .. index + 1];
        std.mem.rotate(Request, moved, index);
        io.running_count -= 1;
        io.completed_count += 1;
    }

    /// This takes one completion, or returns `null` when none is ready.
    pub fn take(io: *IO) ?Completion {
        if (io.completed_count == 0) return null;
        const completed = io.requests[0];
        const pending_count = io.completed_count + io.running_count + io.queued_count;
        @memmove(io.requests[0 .. pending_count - 1], io.requests[1..pending_count]);
        io.completed_count -= 1;
        const user_data = completed.user_data;
        const slot_pending = &io.slots_pending.getPtr(user_data.operation)[user_data.slot];
        assert(slot_pending.*);
        slot_pending.* = false;
        const span: Span = .fromRequest(&completed);
        const spans = io.spans[0..pending_count];
        // Each pending span has its own start address, so the start finds the span.
        const index = std.sort.partitionPoint(Span, spans, span.start, isSpanStartBelow);
        assert(index < spans.len);
        assert(std.meta.eql(spans[index], span));
        @memmove(spans[index .. spans.len - 1], spans[index + 1 ..]);
        return .{ .user_data = user_data, .result = completed.result };
    }

    /// This opens a file of the table, or returns `null` when it is missing.
    /// It gives the lowest free number, as Linux does (`man 2 open`).
    pub fn open(io: *IO, path: [:0]const u8) ?i32 {
        assert(path.len > 0);
        const row = for (io.files, 0..) |file, file_index| {
            if (std.mem.eql(u8, file.path, path)) break file_index;
        } else return null;
        if (io.files[row].contents == null) return null;
        return io.insertOpenFile(.{
            // The table has at most `row_count_max` rows, so the row fits in `u32`.
            .file = .{ .row = @intCast(row), .replace_count = io.files[row].replace_count },
        });
    }

    /// This makes the one socket, or returns `null` when `socket_fail` draws.
    /// It gives the lowest free number, as `open` does.
    pub fn openSocket(io: *IO) ?i32 {
        // The program keeps at most one socket open.
        assert(io.socket == null);
        if (io.drawFault(io.options.socket_fail)) return null;
        const fd = io.insertOpenFile(.socket);
        io.socket = .{
            .server = null,
            .replied_size = 0,
            .received_size = 0,
            .arrival_ms = 0,
            .is_end_reported = false,
        };
        return fd;
    }

    /// This closes a file or the socket, so its number is free again.
    /// Closing an inotify instance drops its events.
    pub fn close(io: *IO, fd: i32) void {
        const index = io.calculateOpenFileIndex(fd);
        const taken = io.requests[0 .. io.completed_count + io.running_count];
        const queued = io.requests[taken.len..][0..io.queued_count];
        switch (io.open_files[index].?) {
            .file => {},
            .terminal => {
                // Linux keeps the terminal open while a request holds it, so none may run here.
                for (taken[io.completed_count..]) |running| assert(running.open_file != .terminal);
                for (queued) |request| assert(request.fd != fd);
            },
            .inotify => {
                // Unlike Linux, the fake drops an instance that a ring read holds.
                // A done read whose completion is not taken is fine.
                // A running file read can hold an old file of this number.
                for (taken[io.completed_count..]) |running| assert(running.open_file != .inotify);
                for (queued) |request| assert(request.fd != fd);
                assert(io.inotify != null);
                io.inotify = null;
            },
            .signalfd => {
                // Linux keeps a signalfd open while a read holds it, so no read may run here.
                for (taken[io.completed_count..]) |running| assert(running.open_file != .signalfd);
                for (queued) |request| assert(request.fd != fd);
                assert(io.signalfd_mask != null);
                io.signalfd_mask = null;
            },
            // Standard output has no number in `open_files`.
            .stdout => unreachable,
            .socket => {
                // The program closes the socket only after its last completion is taken.
                for (taken) |request| assert(request.open_file != .socket);
                for (queued) |request| assert(request.fd != fd);
                assert(io.socket != null);
                io.socket = null;
            },
        }
        io.open_files[index] = null;
    }

    /// This reads a file once from offset 0, or returns `null` when it is gone or replaced.
    /// A result equal to the buffer length means the file may be longer.
    pub fn read(io: *IO, fd: i32, buffer: []u8) ?usize {
        assert(buffer.len > 0);
        const open_file = io.getOpenFile(fd).*;
        assert(open_file == .file);
        return io.copy(open_file, buffer);
    }

    /// This makes the one inotify instance on a row of the table.
    /// It returns `null` when the row is missing or `inotify_open_fail` is set.
    /// Each submit reports new or replaced direct children in table order.
    /// A child made and removed between submits gives no event.
    /// The test changes the table between submits, one change per submit when order matters.
    /// The watched row must stay, so the fake never gives `IN_IGNORED`.
    /// It gives the lowest free number, as `open` does.
    pub fn openInotify(io: *IO, path: [:0]const u8) ?i32 {
        assert(io.inotify == null);
        if (io.options.inotify_open_fail) return null;
        const fd = io.open(path) orelse return null;
        const open_file = io.getOpenFile(fd);
        io.inotify = .{
            .row = open_file.file.row,
            .events = undefined,
            .event_count = 0,
            .replace_counts_seen = undefined,
        };
        open_file.* = .inotify;
        // A folder made before the watch gives no event.
        for (io.files, io.inotify.?.replace_counts_seen[0..io.files.len]) |file, *seen| {
            seen.* = if (file.contents == null) null else file.replace_count;
        }
        return fd;
    }

    /// This opens the one signalfd, or returns `null` when `signalfd_open_fail` is set.
    /// A test sends a signal of the set by adding it to `signals_pending`.
    /// It gives the lowest free number, as `open` does.
    pub fn openSignalfd(io: *IO, signals: linux.sigset_t) ?i32 {
        assert(!std.meta.eql(signals, linux.sigemptyset()));
        // Linux drops these two from the set without an error (`do_signalfd4` in `fs/signalfd.c`).
        assert(!linux.sigismember(&signals, .KILL));
        assert(!linux.sigismember(&signals, .STOP));
        assert(io.signalfd_mask == null);
        if (io.options.signalfd_open_fail) return null;
        const fd = io.insertOpenFile(.signalfd);
        io.signalfd_mask = signals;
        return fd;
    }

    /// This returns the number of a block device in the file table.
    /// A missing file, or one that is not a block device, gives `null`, like the real IO.
    pub fn readDeviceNumber(io: *IO, path: [:0]const u8) ?DeviceNumber {
        assert(path.len > 0);
        for (io.files) |file| {
            if (!std.mem.eql(u8, file.path, path)) continue;
            return if (file.contents == null) null else file.device_number;
        }
        return null;
    }

    /// This returns the leaf's registers from the table.
    /// A leaf not in the table gives zeros, as the real IO does on a CPU that is not x86_64.
    pub fn readCpuid(io: *IO, leaf: u32) CpuidRegisters {
        assert(io.cpuid_leaves.len <= cpuid_leaf_count_max);
        for (io.cpuid_leaves) |row| {
            if (row.leaf == leaf) return row.registers;
        }
        return .{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 };
    }

    /// This returns the fake clock in ms.
    pub fn readClockMs(io: *IO) u64 {
        return io.clock_ms;
    }

    /// This opens the terminal, or returns `null` when there is none or it hung up.
    /// It gives the lowest free number, as `open` does.
    pub fn openTerminal(io: *IO) ?i32 {
        const terminal = io.terminal orelse return null;
        if (terminal.is_hung_up) return null;
        for (io.open_files) |open_file| assert(open_file == null or open_file.? != .terminal);
        const fd = io.insertOpenFile(.terminal);
        const taken = io.requests[0 .. io.completed_count + io.running_count];
        const queued = io.requests[taken.len..][0..io.queued_count];
        for (queued) |request| assert(request.fd != fd);
        return fd;
    }

    /// This returns the size of the terminal, or `null` after a hang up.
    pub fn readDimensions(io: *IO, fd: i32) ?Dimensions {
        const terminal = io.getTerminal(fd) orelse return null;
        return terminal.dimensions;
    }

    /// This says if the process group is in the foreground, or returns `null` after a hang up.
    pub fn readForeground(io: *IO, fd: i32) ?bool {
        const terminal = io.getTerminal(fd) orelse return null;
        return terminal.is_foreground;
    }

    /// This returns the settings of the terminal, or `null` after a hang up.
    pub fn readTermios(io: *IO, fd: i32) ?linux.termios {
        const terminal = io.getTerminal(fd) orelse return null;
        return terminal.termios;
    }

    /// This sets the settings of the terminal, unless it hung up.
    pub fn writeTermios(io: *IO, fd: i32, termios: linux.termios) void {
        io.recordTerminalCall(.write_termios);
        const terminal = io.getTerminal(fd) orelse return;
        terminal.termios = termios;
    }

    /// Writes go out at once here, so nothing is left to throw away.
    pub fn discardTerminalOutput(io: *IO, fd: i32) void {
        io.recordTerminalCall(.discard_terminal_output);
        _ = io.getTerminal(fd);
    }

    /// This writes to the terminal's `output`, or only the first bytes when the write is short.
    /// It returns `null` when the write fails or after a hang up.
    pub fn writeTerminal(io: *IO, fd: i32, buffer: []const u8) ?usize {
        assert(buffer.len > 0);
        io.recordTerminalCall(.write_terminal);
        const terminal = io.getTerminal(fd) orelse return null;
        if (io.drawFault(io.options.write_fail)) return null;
        const size = io.drawWriteSize(buffer.len);
        // The test's writer has room for every byte it expects.
        terminal.output.?.writeAll(buffer[0..size]) catch unreachable;
        return size;
    }

    /// This returns the terminal of a number, or `null` after a hang up.
    /// It asserts that the number is the terminal's.
    fn getTerminal(io: *IO, fd: i32) ?*FakeTerminal {
        assert(io.getOpenFile(fd).* == .terminal);
        const terminal = &io.terminal.?;
        if (terminal.call_count_before_hang_up) |*count| {
            if (count.* == 0) terminal.is_hung_up = true else count.* -= 1;
        }
        return if (terminal.is_hung_up) null else terminal;
    }

    /// This adds a call to the terminal's record, if the test set one.
    fn recordTerminalCall(io: *IO, call: TerminalCall) void {
        const calls = io.terminal.?.calls orelse return;
        // The test's list has room for every call it expects.
        calls.appendBounded(call) catch unreachable;
    }

    /// This queues the new or replaced rows in the watched folder, in table order.
    fn submitInotifyEvents(io: *IO) void {
        if (io.inotify == null) return;
        const inotify = &io.inotify.?;
        const folder = io.files[inotify.row];
        // The watched folder keeps its row and its replace count.
        assert(folder.contents != null);
        assert(folder.replace_count == inotify.replace_counts_seen[inotify.row].?);
        for (io.files, inotify.replace_counts_seen[0..io.files.len]) |file, *seen| {
            const parent = std.fs.path.dirname(file.path) orelse continue;
            if (!std.mem.eql(u8, parent, folder.path)) continue;
            const seen_before = seen.*;
            seen.* = if (file.contents == null) null else file.replace_count;
            const replace_count = seen.* orelse continue;
            // In these fixtures a changed replace count means the child was removed and made again.
            if (seen_before == replace_count) continue;
            inotify.insert(std.fs.path.basename(file.path));
        }
    }

    /// This moves the pending signals into the buffer as whole records, lowest signal first.
    /// It returns the size, `result_too_small` under one record, or `null` while no signal waits.
    /// Linux checks the size before it looks for a signal (`signalfd_read` in `fs/signalfd.c`).
    fn readSignalfd(io: *IO, buffer: []u8) ?i32 {
        assert(io.signalfd_mask != null);
        if (buffer.len < signal_record_size) return result_too_small;
        if (std.meta.eql(io.signals_pending, linux.sigemptyset())) return null;
        var size: usize = 0;
        for (1..linux.NSIG) |number| {
            if (size + signal_record_size > buffer.len) break;
            // The number is below `NSIG`, so it fits in `u32`.
            const signal: linux.SIG = @fromBackingInt(@as(u32, @intCast(number)));
            if (!linux.sigismember(&io.signals_pending, signal)) continue;
            linux.sigdelset(&io.signals_pending, signal);
            var record = std.mem.zeroes(linux.signalfd_siginfo);
            record.signo = @backingInt(signal);
            @memcpy(buffer[size..][0..signal_record_size], std.mem.asBytes(&record));
            size += signal_record_size;
        }
        assert(size > 0);
        comptime assert((linux.NSIG - 1) * signal_record_size <= std.math.maxInt(i32));
        return @intCast(size);
    }

    /// This returns the result of a ring read of the terminal, or `null` while it waits.
    /// A read looks at the foreground when the kernel takes it and when bytes wake it
    /// (`n_tty_read` in `drivers/tty/n_tty.c`).
    fn completeTerminalRead(io: *IO, running: *const Request) ?i32 {
        const terminal = &io.terminal.?;
        // A hang up wakes the read, which gives 0 (`hung_up_tty_read` in `drivers/tty/tty_io.c`).
        if (terminal.is_hung_up) return 0;
        if (terminal.input.len == 0 and running.ready_ms > io.clock_ms) return null;
        if (!terminal.is_foreground) return result_io_error;
        // Only `terminal_again` makes a read in the foreground ready with no byte to take.
        if (terminal.input.len == 0) return result_again;
        const buffer = running.kind.read;
        const size = @min(buffer.len, terminal.input.len, read_size_max);
        @memcpy(buffer[0..size], terminal.input[0..size]);
        terminal.input = terminal.input[size..];
        comptime assert(read_size_max <= std.math.maxInt(i32));
        return @intCast(size);
    }

    /// This returns the result of a ring write to `output`.
    /// It writes the bytes, or only the first ones when the write is short.
    fn completeWrite(io: *IO, output: *std.Io.Writer, buffer: []const u8, result_failed: i32) i32 {
        assert(result_failed < 0);
        if (io.drawFault(io.options.write_fail)) return result_failed;
        const size = io.drawWriteSize(buffer.len);
        // The test's writer has room for every byte it expects.
        output.writeAll(buffer[0..size]) catch unreachable;
        // The `queueWrite` call asserts that the size fits.
        return @intCast(size);
    }

    /// This returns how many bytes a write of `size` bytes takes.
    /// It takes all, or 1 to `size - 1` when `write_short` draws.
    fn drawWriteSize(io: *IO, size: usize) usize {
        assert(size > 0);
        if (size == 1 or !io.drawFault(io.options.write_short)) return size;
        return io.generator.random().intRangeLessThan(usize, 1, size);
    }

    /// This returns what an open file number points to.
    /// It asserts that the number is open.
    fn getOpenFile(io: *IO, fd: i32) *OpenFile {
        return &io.open_files[io.calculateOpenFileIndex(fd)].?;
    }

    /// This returns the index of an open file number in `open_files`.
    fn calculateOpenFileIndex(io: *const IO, fd: i32) usize {
        assert(fd >= fd_min);
        assert(fd < fd_min + open_file_count_max);
        const index: usize = @intCast(fd - fd_min);
        assert(io.open_files[index] != null);
        return index;
    }

    /// This puts an open file at the lowest free number, and returns the number.
    fn insertOpenFile(io: *IO, open_file: OpenFile) i32 {
        for (&io.open_files, fd_min..) |*entry, fd| {
            if (entry.* != null) continue;
            entry.* = open_file;
            // The number is below 259, so it fits in `i32`.
            return @intCast(fd);
        }
        // A test opens at most `open_file_count_max` files.
        unreachable;
    }

    /// This copies a file into a buffer.
    /// It returns `null` when the file is gone or replaced since it was opened.
    fn copy(io: *const IO, open_file: OpenFile, buffer: []u8) ?usize {
        assert(open_file == .file);
        const file = io.files[open_file.file.row];
        const contents = file.contents orelse return null;
        if (file.replace_count != open_file.file.replace_count) return null;
        const size = @min(buffer.len, contents.len, read_size_max);
        @memcpy(buffer[0..size], contents[0..size]);
        return size;
    }

    /// This returns the time a request that the kernel takes now is done.
    /// It is now, or 1 ms to 2 ticks later when `slow` draws.
    fn drawReadyMs(io: *IO, slow: Chance) u64 {
        if (!io.drawFault(slow)) return io.clock_ms;
        return io.clock_ms + io.generator.random().intRangeAtMost(u64, 1, 2 * constants.tick_ms);
    }

    /// This draws whether a fault happens.
    fn drawFault(io: *IO, fault: Chance) bool {
        assert(fault.denominator > 0);
        assert(fault.numerator <= fault.denominator);
        return io.generator.random().uintLessThan(u32, fault.denominator) < fault.numerator;
    }
};

const testing = std.testing;

/// These are the files of the tests that change no file.
const test_files = [_]FakeFile{
    .{ .path = "/proc/loadavg", .contents = "1" },
    .{ .path = "/proc/stat", .contents = "cpu" },
};

/// This makes a fake kernel and opens `/proc/loadavg`, which every table of these tests has.
fn testOpen(files: []const FakeFile, options: Options) struct { IO, i32 } {
    var io = IO.init(files, options);
    const fd = io.open("/proc/loadavg").?;
    return .{ io, fd };
}

/// This closes the file and checks that no other file is open.
fn testClose(io: *IO, fd: i32) void {
    io.close(fd);
    io.deinit();
}

/// This is the reference check for `findSpanInsertIndex`.
fn isSpanOverlapping(spans: []const Span, span: Span) bool {
    for (spans) |other| {
        if (other.start < span.end and span.start < other.end) return true;
    }
    return false;
}

/// This removes a random span and returns the remaining count.
fn removeRandomSpan(random: std.Random, spans: []Span) usize {
    assert(spans.len > 0);
    const index = random.uintLessThan(usize, spans.len);
    @memmove(spans[index .. spans.len - 1], spans[index + 1 ..]);
    return spans.len - 1;
}

/// This is the user data of the socket requests in these tests.
const test_user_data: UserData = .{ .operation = .socket };

/// This is a loopback address with the fake server's default port.
const test_address: Address = .{
    .port = std.mem.nativeToBig(u16, 9143),
    .addr = std.mem.nativeToBig(u32, 0x7f000001),
};

/// This makes the socket and connects it to the server that `io.server` holds.
fn testConnect(io: *IO) !i32 {
    const fd = io.openSocket().?;
    io.queueConnect(test_user_data, fd, &test_address);
    io.submit();
    try testing.expectEqual(Completion{ .user_data = test_user_data, .result = 0 }, io.take().?);
    return fd;
}

/// This is the request that the tests send.
const test_request = "GET";

/// This is the result of a whole send of the request.
const test_request_size: i32 = test_request.len;

/// This sends the request and returns the result.
fn testSend(io: *IO, fd: i32) i32 {
    io.queueSend(test_user_data, fd, test_request);
    io.submit();
    return io.take().?.result;
}

/// This receives once, or returns `null` while the receive waits.
fn testReceive(io: *IO, fd: i32, buffer: []u8) ?i32 {
    io.queueReceive(test_user_data, fd, buffer);
    io.submit();
    const completion = io.take() orelse return null;
    return completion.result;
}

/// This cancels the waiting request of the socket and checks its completion.
fn testCancel(io: *IO, fd: i32) !void {
    io.cancelSync(fd);
    const completion: Completion = .{ .user_data = test_user_data, .result = result_canceled };
    try testing.expectEqual(completion, io.take().?);
}

test "findSpanInsertIndex" {
    const spans = [_]Span{ .{ .start = 10, .end = 20 }, .{ .start = 30, .end = 40 } };
    const cases = [_]struct { span: Span, index: ?usize }{
        .{ .span = .{ .start = 0, .end = 10 }, .index = 0 },
        .{ .span = .{ .start = 0, .end = 11 }, .index = null },
        .{ .span = .{ .start = 20, .end = 30 }, .index = 1 },
        .{ .span = .{ .start = 19, .end = 30 }, .index = null },
        .{ .span = .{ .start = 20, .end = 31 }, .index = null },
        .{ .span = .{ .start = 40, .end = 50 }, .index = 2 },
        .{ .span = .{ .start = 39, .end = 50 }, .index = null },
        .{ .span = .{ .start = 10, .end = 20 }, .index = null },
        .{ .span = .{ .start = 12, .end = 15 }, .index = null },
        .{ .span = .{ .start = 5, .end = 45 }, .index = null },
    };
    for (cases) |case| try testing.expectEqual(case.index, findSpanInsertIndex(&spans, case.span));
}

test "findSpanInsertIndex when there are no spans" {
    try testing.expectEqual(0, findSpanInsertIndex(&.{}, .{ .start = 10, .end = 20 }));
}

test "findSpanInsertIndex when the spans are random" {
    var generator: std.Random.DefaultPrng = .init(1);
    const random = generator.random();
    var spans: [64]Span = undefined;
    var span_count: usize = 0;
    var overlap_count: u32 = 0;
    for (0..10_000) |_| {
        // With seed 1 the count stays below the array size.
        assert(span_count < spans.len);
        const start = random.uintLessThan(usize, 2048);
        const span: Span = .{ .start = start, .end = start + random.intRangeAtMost(usize, 1, 32) };
        const index = findSpanInsertIndex(spans[0..span_count], span);
        try testing.expectEqual(isSpanOverlapping(spans[0..span_count], span), index == null);
        if (index) |insert_index| {
            @memmove(spans[insert_index + 1 .. span_count + 1], spans[insert_index..span_count]);
            spans[insert_index] = span;
            span_count += 1;
            for (spans[0 .. span_count - 1], spans[1..span_count]) |left, right| {
                try testing.expect(left.end <= right.start);
            }
        } else {
            span_count = removeRandomSpan(random, spans[0..span_count]);
            overlap_count += 1;
        }
    }
    try testing.expect(overlap_count > 0);
}

test "IO.init" {
    var io = IO.init(&test_files, .{ .seed = 1 });
    defer io.deinit();
    try testing.expect(io.clock_ms >= 1);
    try testing.expect(io.clock_ms <= clock_start_ms_max);
    try testing.expectEqual(io.clock_ms, IO.init(&test_files, .{ .seed = 1 }).clock_ms);
    try testing.expectEqual(0, io.queued_count + io.running_count + io.completed_count);
}

test "IO.init when the table has 256 rows" {
    // This is the most rows `init` allows, each with its own path.
    var paths: [row_count_max][3:0]u8 = undefined;
    var files: [row_count_max]FakeFile = undefined;
    for (&paths, &files, 0..) |*path, *file, index| {
        const high: u8 = @intCast(index / 16);
        const low: u8 = @intCast(index % 16);
        path.* = .{ '/', 'a' + high, 'a' + low };
        file.* = .{ .path = path, .contents = "1" };
    }
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    const fd = io.open(&paths[row_count_max - 1]).?;
    defer io.close(fd);
    var buffer: [1]u8 = undefined;
    try testing.expectEqual(1, io.read(fd, &buffer));
}

test "IO.init when two runs share the seed" {
    const half: Chance = .{ .numerator = 1, .denominator = 2 };
    const options: Options = .{
        .seed = 7,
        .read_slow = half,
        .submit_partial = half,
        .wait_early = half,
        .wait_late = half,
        .clock_jump = half,
        .completion_shuffle = half,
    };
    var first, const first_fd = testOpen(&test_files, options);
    defer testClose(&first, first_fd);
    var second, const second_fd = testOpen(&test_files, options);
    defer testClose(&second, second_fd);

    // Each round queues one read in each run.
    // This is enough rounds for every fault to happen.
    var buffers: [2][64][8]u8 = undefined;
    var completion_count: u32 = 0;
    for (&buffers[0], &buffers[1], 0..) |*first_buffer, *second_buffer, slot| {
        const user_data: UserData = .{ .operation = .file_read, .slot = @intCast(slot) };
        first.queueRead(user_data, first_fd, first_buffer);
        second.queueRead(user_data, second_fd, second_buffer);
        first.submitAndWait(constants.tick_ms);
        second.submitAndWait(constants.tick_ms);
        try testing.expectEqual(first.readClockMs(), second.readClockMs());
        while (first.take()) |completion| {
            try testing.expectEqual(completion, second.take());
            completion_count += 1;
        }
        try testing.expectEqual(null, second.take());
    }
    try testing.expect(completion_count > 0);
}

test "IO.deinit" {
    var io = IO.init(&test_files, .{ .seed = 1 });
    const fd = io.open("/proc/loadavg").?;
    io.close(fd);
    io.deinit();
}

test "IO.queueRead" {
    const files = [_]FakeFile{.{ .path = "/proc/loadavg", .contents = "abc" }};
    var io, const fd = testOpen(&files, .{ .seed = 1 });
    defer testClose(&io, fd);

    var buffer: [8]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    try testing.expectEqualSlices(u8, &@as([8]u8, @splat(junk)), &buffer);
    try testing.expectEqual(1, io.queued_count);
    try testing.expectEqual(null, io.take());
    io.submit();
    try testing.expectEqual(3, io.take().?.result);
    try testing.expectEqualSlices(u8, "abc" ++ @as([5]u8, @splat(junk)), &buffer);
}

test "IO.queueRead when 256 reads are pending" {
    var io, const fd = testOpen(&test_files, .{ .seed = 1 });
    defer testClose(&io, fd);

    // This is the most `queueRead` allows.
    var buffers: [submission_entry_count][1]u8 = undefined;
    for (&buffers, 0..) |*buffer, slot| {
        io.queueRead(.{ .operation = .file_read, .slot = @intCast(slot) }, fd, buffer);
    }
    io.submit();
    // A read counts until its completion is taken, so one take makes room for one read.
    try testing.expectEqual(0, io.take().?.user_data.slot);
    io.queueRead(.{ .operation = .file_read, .slot = 0 }, fd, &buffers[0]);
    io.submit();
    for (buffers[1..], 1..) |buffer, slot| {
        const completion = io.take().?;
        try testing.expectEqual(slot, completion.user_data.slot);
        try testing.expectEqual(1, completion.result);
        try testing.expectEqual('1', buffer[0]);
    }
    try testing.expectEqual(0, io.take().?.user_data.slot);
    try testing.expectEqual(null, io.take());
}

test "IO.queueRead when buffers touch" {
    var io, const fd = testOpen(&test_files, .{ .seed = 1 });
    defer testClose(&io, fd);

    // Each buffer ends where the next starts.
    // They are queued in both orders.
    var buffers: [3][1]u8 = undefined;
    for ([_]u16{ 1, 0, 2 }) |slot| {
        io.queueRead(.{ .operation = .file_read, .slot = slot }, fd, &buffers[slot]);
    }
    io.submit();
    for ([_]u16{ 1, 0, 2 }) |slot| try testing.expectEqual(slot, io.take().?.user_data.slot);
    try testing.expectEqualSlices(u8, "111", std.mem.asBytes(&buffers));
}

test "IO.queueConnect" {
    const cases = [_]struct { connect: FakeServer.Connect, result: i32 }{
        .{ .connect = .accept, .result = 0 },
        .{ .connect = .refuse, .result = result_refused },
    };
    for (cases) |case| {
        var io = IO.init(&.{}, .{ .seed = 1 });
        defer io.deinit();
        io.server = .{ .connect = case.connect };
        const fd = io.openSocket().?;
        defer io.close(fd);

        const start_ms = io.readClockMs();
        io.queueConnect(test_user_data, fd, &test_address);
        io.submit();
        // The connect is done at the submit.
        const completion: Completion = .{ .user_data = test_user_data, .result = case.result };
        try testing.expectEqual(completion, io.take().?);
        try testing.expectEqual(start_ms, io.readClockMs());
    }
}

test "IO.queueConnect when the port differs" {
    // The server listens on 9143 only, so even a server that hangs refuses another port.
    const cases = [_]struct { port: u16, connect: FakeServer.Connect, result: i32 }{
        .{ .port = 9142, .connect = .accept, .result = result_refused },
        .{ .port = 9143, .connect = .accept, .result = 0 },
        .{ .port = 9144, .connect = .accept, .result = result_refused },
        .{ .port = 9144, .connect = .hang, .result = result_refused },
    };
    for (cases) |case| {
        var io = IO.init(&.{}, .{ .seed = 1 });
        defer io.deinit();
        io.server = .{ .port = case.port, .connect = case.connect };
        const fd = io.openSocket().?;
        defer io.close(fd);

        io.queueConnect(test_user_data, fd, &test_address);
        io.submit();
        const completion: Completion = .{ .user_data = test_user_data, .result = case.result };
        try testing.expectEqual(completion, io.take().?);
    }
}

test "IO.queueConnect when the server hangs" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    io.server = .{ .connect = .hang };
    const fd = io.openSocket().?;
    defer io.close(fd);

    const start_ms = io.readClockMs();
    io.queueConnect(test_user_data, fd, &test_address);
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(start_ms + constants.tick_ms, io.readClockMs());
    try testing.expectEqual(null, io.take());
    // The server the kernel took stays, so a change does not end the wait.
    io.server = .{ .connect = .accept };
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(null, io.take());
    try testCancel(&io, fd);
}

test "IO.queueConnect when the connect is slow" {
    var io = IO.init(&.{}, .{ .seed = 1, .connect_slow = .always });
    defer io.deinit();
    const fd = io.openSocket().?;
    defer io.close(fd);

    const start_ms = io.readClockMs();
    io.queueConnect(test_user_data, fd, &test_address);
    io.submit();
    try testing.expectEqual(null, io.take());
    const ready_ms = io.requests[0].ready_ms;
    try testing.expect(ready_ms >= start_ms + 1);
    try testing.expect(ready_ms <= start_ms + 2 * constants.tick_ms);
    // Two waits reach any time up to 2 ticks.
    io.submitAndWait(constants.tick_ms);
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(0, io.take().?.result);
    try testing.expectEqual(ready_ms, io.readClockMs());
}

test "IO.queueConnect when the server changes" {
    var io = IO.init(&.{}, .{ .seed = 1, .submit_partial = .always });
    defer io.deinit();
    io.server = .{ .connect = .refuse };
    const fd = io.openSocket().?;
    defer io.close(fd);

    // With one request queued, the kernel takes none.
    io.queueConnect(test_user_data, fd, &test_address);
    io.submit();
    try testing.expectEqual(1, io.queued_count);
    // The kernel reads the server when it takes the connect.
    io.server = .{ .connect = .accept };
    io.options.submit_partial = .never;
    io.submit();
    try testing.expectEqual(0, io.take().?.result);
}

test "IO.queueSend" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    io.server = .{ .response = "ab" };
    const fd = try testConnect(&io);
    defer io.close(fd);

    // The send is whole and done at the submit.
    // Each request gets one response.
    var buffer: [8]u8 = undefined;
    for (0..2) |_| {
        try testing.expectEqual(test_request_size, testSend(&io, fd));
        try testing.expectEqual(2, testReceive(&io, fd, &buffer));
        try testing.expectEqualStrings("ab", buffer[0..2]);
    }
}

test "IO.queueSend when the server ends" {
    // The server ends at once, or after its first reply.
    const cases = [_]struct { size: u64, reset: bool, result: i32 }{
        .{ .size = 0, .reset = false, .result = test_request_size },
        .{ .size = 0, .reset = true, .result = result_reset },
        .{ .size = 2, .reset = false, .result = test_request_size },
        .{ .size = 2, .reset = true, .result = result_reset },
    };
    for (cases) |case| {
        var io = IO.init(&.{}, .{ .seed = 1 });
        defer io.deinit();
        io.server = .{ .response = "ab", .end = .{ .size = case.size, .reset = case.reset } };
        const fd = try testConnect(&io);
        defer io.close(fd);

        var buffer: [8]u8 = undefined;
        if (case.size > 0) {
            try testing.expectEqual(test_request_size, testSend(&io, fd));
            try testing.expectEqual(2, testReceive(&io, fd, &buffer));
        }
        try testing.expectEqual(case.result, testSend(&io, fd));
        if (!case.reset) try testing.expectEqual(0, testReceive(&io, fd, &buffer));
        try testing.expect(io.socket.?.is_end_reported);
    }
}

test "IO.queueReceive" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    io.server = .{ .response = "abc" };
    const fd = try testConnect(&io);
    defer io.close(fd);
    try testing.expectEqual(test_request_size, testSend(&io, fd));

    // The buffer holds junk until the receive is done.
    var buffer: [8]u8 = undefined;
    io.queueReceive(test_user_data, fd, &buffer);
    try testing.expectEqualSlices(u8, &@as([8]u8, @splat(junk)), &buffer);
    io.submit();
    try testing.expectEqual(Completion{ .user_data = test_user_data, .result = 3 }, io.take().?);
    try testing.expectEqualSlices(u8, "abc" ++ @as([5]u8, @splat(junk)), &buffer);
    // With no new request, the next receive waits.
    try testing.expectEqual(null, testReceive(&io, fd, &buffer));
    try testing.expectEqualSlices(u8, &@as([8]u8, @splat(junk)), &buffer);
    try testCancel(&io, fd);
}

test "IO.queueReceive when the server sends pieces" {
    // A piece of 1 KiB leaves 1 byte of this response.
    // Its bytes differ, so a piece from the wrong place fails.
    var response: [1025]u8 = undefined;
    for (&response, 0..) |*byte, index| byte.* = std.ascii.lowercase[index % 26];
    const cases = [_]struct { piece_size_max: u32, buffer_size: usize, sizes: [2]u16 }{
        .{ .piece_size_max = 1, .buffer_size = 2048, .sizes = .{ 1, 1 } },
        .{ .piece_size_max = 2, .buffer_size = 2048, .sizes = .{ 2, 2 } },
        .{ .piece_size_max = 1025, .buffer_size = 1024, .sizes = .{ 1024, 1 } },
        .{ .piece_size_max = 1024, .buffer_size = 2048, .sizes = .{ 1024, 1 } },
        .{ .piece_size_max = 1024, .buffer_size = 100, .sizes = .{ 100, 100 } },
    };
    for (cases) |case| {
        var io = IO.init(&.{}, .{ .seed = 1 });
        defer io.deinit();
        io.server = .{ .response = &response, .piece_size_max = case.piece_size_max };
        const fd = try testConnect(&io);
        defer io.close(fd);
        try testing.expectEqual(test_request_size, testSend(&io, fd));

        var buffer: [2048]u8 = undefined;
        var offset: usize = 0;
        for (case.sizes) |size| {
            const result: i32 = size;
            try testing.expectEqual(result, testReceive(&io, fd, buffer[0..case.buffer_size]));
            try testing.expectEqualSlices(u8, response[offset..][0..size], buffer[0..size]);
            offset += size;
        }
    }
}

test "IO.queueReceive when the server ends" {
    // The response has 5 bytes.
    // The first receive gives `size` bytes, unless `size` is 0.
    // The next receive gives `result`.
    const cases = [_]struct { end: ?FakeServer.End, size: u8, result: ?i32 }{
        .{ .end = .{ .size = 0, .reset = false }, .size = 0, .result = 0 },
        .{ .end = .{ .size = 4, .reset = false }, .size = 4, .result = 0 },
        .{ .end = .{ .size = 5, .reset = false }, .size = 5, .result = 0 },
        .{ .end = .{ .size = 6, .reset = false }, .size = 5, .result = null },
        .{ .end = .{ .size = 4, .reset = true }, .size = 4, .result = result_reset },
        .{ .end = null, .size = 5, .result = null },
    };
    for (cases) |case| {
        var io = IO.init(&.{}, .{ .seed = 1 });
        defer io.deinit();
        io.server = .{ .response = "abcde", .end = case.end };
        const fd = try testConnect(&io);
        defer io.close(fd);
        try testing.expectEqual(test_request_size, testSend(&io, fd));

        var buffer: [8]u8 = undefined;
        if (case.size > 0) {
            try testing.expectEqual(@as(?i32, case.size), testReceive(&io, fd, &buffer));
            try testing.expectEqualStrings("abcde"[0..case.size], buffer[0..case.size]);
        }
        const result = testReceive(&io, fd, &buffer);
        try testing.expectEqual(case.result, result);
        if (result == null) try testCancel(&io, fd);
    }
}

test "IO.queueReceive when the server ends in the second response" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    io.server = .{ .response = "abcde", .end = .{ .size = 6, .reset = false } };
    const fd = try testConnect(&io);
    defer io.close(fd);

    var buffer: [8]u8 = undefined;
    try testing.expectEqual(test_request_size, testSend(&io, fd));
    try testing.expectEqual(5, testReceive(&io, fd, &buffer));
    try testing.expectEqualStrings("abcde", buffer[0..5]);
    try testing.expectEqual(test_request_size, testSend(&io, fd));
    try testing.expectEqual(1, testReceive(&io, fd, &buffer));
    try testing.expectEqualStrings("a", buffer[0..1]);
    try testing.expectEqual(0, testReceive(&io, fd, &buffer));
}

test "IO.queueReceive when the reply is slow" {
    // The reply arrives at the submit, at the end of the first wait, or 1 ms after it.
    const cases = [_]struct { delay_ms: u64, wait_count: u32 }{
        .{ .delay_ms = 0, .wait_count = 0 },
        .{ .delay_ms = 20, .wait_count = 1 },
        .{ .delay_ms = 21, .wait_count = 2 },
    };
    for (cases) |case| {
        var io = IO.init(&.{}, .{ .seed = 1, .reply_slow = .always });
        defer io.deinit();
        // The server ends with its reply, so the end is late too.
        io.server = .{ .response = "ab", .end = .{ .size = 2, .reset = false } };
        const fd = try testConnect(&io);
        defer io.close(fd);
        const start_ms = io.readClockMs();
        try testing.expectEqual(test_request_size, testSend(&io, fd));
        const arrival_ms = io.socket.?.arrival_ms;
        try testing.expect(arrival_ms >= start_ms + 1);
        try testing.expect(arrival_ms <= start_ms + 2 * constants.tick_ms);

        io.socket.?.arrival_ms = start_ms + case.delay_ms;
        var buffer: [8]u8 = undefined;
        io.queueReceive(test_user_data, fd, &buffer);
        io.submit();
        for (0..case.wait_count) |_| {
            try testing.expectEqual(null, io.take());
            try testing.expectEqualSlices(u8, &@as([8]u8, @splat(junk)), &buffer);
            io.submitAndWait(20);
        }
        try testing.expectEqual(start_ms + case.delay_ms, io.readClockMs());
        try testing.expectEqual(2, io.take().?.result);
        try testing.expectEqualStrings("ab", buffer[0..2]);
        try testing.expectEqual(0, testReceive(&io, fd, &buffer));
    }
}

test "IO.queueReceive when the server is silent" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    io.server = .{ .response = "" };
    const fd = try testConnect(&io);
    defer io.close(fd);
    try testing.expectEqual(test_request_size, testSend(&io, fd));

    const start_ms = io.readClockMs();
    var buffer: [8]u8 = undefined;
    io.queueReceive(test_user_data, fd, &buffer);
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(start_ms + constants.tick_ms, io.readClockMs());
    try testing.expectEqual(null, io.take());
    try testCancel(&io, fd);
}

/// This writes once through the ring and returns the result.
fn testWrite(io: *IO, fd: i32, bytes: []const u8) !i32 {
    const operation: Operation = if (fd == std.posix.STDOUT_FILENO) .line_write else .frame_write;
    const user_data: UserData = .{ .operation = operation };
    io.queueWrite(user_data, fd, bytes);
    io.submit();
    const completion = io.take().?;
    try testing.expectEqual(user_data, completion.user_data);
    return completion.result;
}

test "IO.queueWrite" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    var buffer: [8]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&buffer);
    io.stdout = &stdout;

    // The write is whole and done at the submit.
    try testing.expectEqual(3, try testWrite(&io, std.posix.STDOUT_FILENO, "{}\n"));
    try testing.expectEqualStrings("{}\n", stdout.buffered());
}

test "IO.queueWrite when the write is short" {
    var io = IO.init(&.{}, .{ .seed = 1, .write_short = .always });
    defer io.deinit();
    var buffer: [8]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&buffer);
    io.stdout = &stdout;

    // A short write takes the first bytes, at least one.
    const size = try testWrite(&io, std.posix.STDOUT_FILENO, "{}\n");
    try testing.expect(size >= 1);
    try testing.expect(size < 3);
    try testing.expectEqualStrings("{}\n"[0..@intCast(size)], stdout.buffered());
    // A single byte is always whole.
    stdout.end = 0;
    try testing.expectEqual(1, try testWrite(&io, std.posix.STDOUT_FILENO, "\n"));
    try testing.expectEqualStrings("\n", stdout.buffered());
}

test "IO.queueWrite when the write fails" {
    var io = IO.init(&.{}, .{ .seed = 1, .write_fail = .always });
    defer io.deinit();
    var buffer: [8]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&buffer);
    io.stdout = &stdout;

    try testing.expectEqual(result_no_space, try testWrite(&io, std.posix.STDOUT_FILENO, "{}\n"));
    try testing.expectEqualStrings("", stdout.buffered());
}

test "IO.cancelSync" {
    const options: Options = .{ .seed = 1, .read_slow = .always, .connect_slow = .always };
    var io, const file_fd = testOpen(&test_files, options);
    defer testClose(&io, file_fd);
    const fd = io.openSocket().?;
    defer io.close(fd);

    // The cancel ends a connect that the server would accept.
    // It ends only the socket's request.
    var buffer: [8]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, file_fd, &buffer);
    io.queueConnect(test_user_data, fd, &test_address);
    io.submit();
    try testing.expectEqual(2, io.running_count);
    try testCancel(&io, fd);
    try testing.expectEqual(1, io.running_count);
    // Two waits reach any time up to 2 ticks.
    io.submitAndWait(constants.tick_ms);
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(1, io.take().?.result);
}

test "IO.cancelSync when the kernel has not taken the request" {
    var io = IO.init(&.{}, .{ .seed = 1, .submit_partial = .always });
    defer io.deinit();
    const fd = io.openSocket().?;
    defer io.close(fd);

    // With one request queued, the kernel takes none.
    io.queueConnect(test_user_data, fd, &test_address);
    io.submit();
    io.cancelSync(fd);
    try testing.expectEqual(null, io.take());
    try testing.expectEqual(1, io.queued_count);
    io.options.submit_partial = .never;
    io.submit();
    try testing.expectEqual(0, io.take().?.result);
}

test "IO.cancelSync when the completion is ready" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    const fd = io.openSocket().?;
    defer io.close(fd);

    io.queueConnect(test_user_data, fd, &test_address);
    io.submit();
    io.cancelSync(fd);
    try testing.expectEqual(0, io.take().?.result);
    try testing.expectEqual(null, io.take());
}

test "IO.submit" {
    var io, const loadavg_fd = testOpen(&test_files, .{ .seed = 1 });
    defer testClose(&io, loadavg_fd);
    const stat_fd = io.open("/proc/stat").?;
    defer io.close(stat_fd);

    const loadavg_user_data: UserData = .{ .operation = .file_read, .slot = 1 };
    const stat_user_data: UserData = .{ .operation = .file_read, .slot = 2 };
    var loadavg_buffer: [16]u8 = undefined;
    var stat_buffer: [16]u8 = undefined;
    io.queueRead(loadavg_user_data, loadavg_fd, &loadavg_buffer);
    io.queueRead(stat_user_data, stat_fd, &stat_buffer);
    io.submit();
    // Both are done at once, in order.
    try testing.expectEqual(Completion{ .user_data = loadavg_user_data, .result = 1 }, io.take().?);
    try testing.expectEqual(Completion{ .user_data = stat_user_data, .result = 3 }, io.take().?);
    try testing.expectEqualStrings("1", loadavg_buffer[0..1]);
    try testing.expectEqualStrings("cpu", stat_buffer[0..3]);
}

test "IO.submit when nothing is queued" {
    var io = IO.init(&.{}, .{ .seed = 1, .submit_partial = .always });
    defer io.deinit();
    // A submit draws a count only when a read is queued, so it draws none here.
    io.submit();
    try testing.expectEqual(null, io.take());
}

test "IO.submit when the kernel takes only some" {
    var io, const fd = testOpen(&test_files, .{ .seed = 1, .submit_partial = .always });
    defer testClose(&io, fd);

    // With one read queued, the kernel takes none.
    var buffers: [3][1]u8 = undefined;
    io.queueRead(.{ .operation = .file_read, .slot = 0 }, fd, &buffers[0]);
    io.submit();
    try testing.expectEqual(1, io.queued_count);
    for (buffers[1..], 1..) |*buffer, slot| {
        io.queueRead(.{ .operation = .file_read, .slot = @intCast(slot) }, fd, buffer);
    }
    io.submit();
    const taken_count = buffers.len - io.queued_count;
    // With this seed the kernel takes some.
    try testing.expect(taken_count > 0);
    try testing.expect(taken_count < buffers.len);
    // The kernel takes the first reads.
    // The next submit takes the rest.
    for (0..taken_count) |slot| try testing.expectEqual(slot, io.take().?.user_data.slot);
    try testing.expectEqual(null, io.take());
    io.options.submit_partial = .never;
    io.submit();
    for (taken_count..buffers.len) |slot| {
        try testing.expectEqual(slot, io.take().?.user_data.slot);
    }
    try testing.expectEqual(null, io.take());
}

test "IO.submit when the file number is closed" {
    var io = IO.init(&test_files, .{ .seed = 1 });
    defer io.deinit();

    // Linux looks up the number when the kernel takes the read.
    const loadavg_fd = io.open("/proc/loadavg").?;
    var buffer: [8]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, loadavg_fd, &buffer);
    io.close(loadavg_fd);
    const stat_fd = io.open("/proc/stat").?;
    try testing.expectEqual(loadavg_fd, stat_fd);
    defer io.close(stat_fd);
    io.submit();
    try testing.expectEqual(3, io.take().?.result);
}

test "IO.submit when a read is slow" {
    var io, const fd = testOpen(&test_files, .{ .seed = 1, .read_slow = .always });
    defer testClose(&io, fd);

    const start_ms = io.readClockMs();
    var buffer: [1]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    try testing.expectEqual(null, io.take());
    const ready_ms = io.requests[0].ready_ms;
    try testing.expect(ready_ms >= start_ms + 1);
    try testing.expect(ready_ms <= start_ms + 2 * constants.tick_ms);
    // Two waits reach any time up to 2 ticks.
    io.submitAndWait(constants.tick_ms);
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(1, io.take().?.result);
    try testing.expectEqual(ready_ms, io.readClockMs());
}

test "IO.submitAndWait" {
    var io, const fd = testOpen(&test_files, .{ .seed = 1, .read_slow = .always });
    defer testClose(&io, fd);

    const start_ms = io.readClockMs();
    var buffer: [1]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    io.requests[0].ready_ms = start_ms + 10;
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(start_ms + 10, io.readClockMs());
    try testing.expectEqual(1, io.take().?.result);
}

test "IO.submitAndWait when a read is ready at the timeout" {
    var io, const fd = testOpen(&test_files, .{ .seed = 1, .read_slow = .always });
    defer testClose(&io, fd);

    const start_ms = io.readClockMs();
    var buffer: [1]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    io.requests[0].ready_ms = start_ms + 20;
    io.submitAndWait(20);
    try testing.expectEqual(start_ms + 20, io.readClockMs());
    try testing.expectEqual(1, io.take().?.result);
}

test "IO.submitAndWait when a read is ready 1 ms after the timeout" {
    var io, const fd = testOpen(&test_files, .{ .seed = 1, .read_slow = .always });
    defer testClose(&io, fd);

    const start_ms = io.readClockMs();
    var buffer: [1]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    io.requests[0].ready_ms = start_ms + 21;
    io.submitAndWait(20);
    try testing.expectEqual(start_ms + 20, io.readClockMs());
    try testing.expectEqual(null, io.take());
    // The next wait finishes it.
    io.submitAndWait(20);
    try testing.expectEqual(start_ms + 21, io.readClockMs());
    try testing.expectEqual(1, io.take().?.result);
}

test "IO.submitAndWait when a completion is ready" {
    var io, const fd = testOpen(&test_files, .{ .seed = 1 });
    defer testClose(&io, fd);

    const start_ms = io.readClockMs();
    var buffer: [1]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(start_ms, io.readClockMs());
    try testing.expectEqual(1, io.take().?.result);
}

test "IO.submitAndWait when nothing completes" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    // These are the shortest and the longest wait allowed.
    for ([_]u64{ 1, constants.tick_ms }) |timeout_ms| {
        const start_ms = io.readClockMs();
        io.submitAndWait(timeout_ms);
        try testing.expectEqual(start_ms + timeout_ms, io.readClockMs());
    }
    try testing.expectEqual(null, io.take());
}

test "IO.submitAndWait when the kernel takes only some" {
    var io, const fd = testOpen(&test_files, .{ .seed = 1, .submit_partial = .always });
    defer testClose(&io, fd);

    // With one read queued, the kernel takes none, so the wait returns at once.
    const start_ms = io.readClockMs();
    var buffer: [1]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(1, io.queued_count);
    try testing.expectEqual(0, io.completed_count);
    try testing.expectEqual(start_ms, io.readClockMs());
    io.options.submit_partial = .never;
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(start_ms, io.readClockMs());
    try testing.expectEqual(1, io.take().?.result);
}

test "IO.submitAndWait when a fault changes the wait" {
    const cases = [_]struct { options: Options, wait_ms_min: u64, wait_ms_max: u64 }{
        .{ .options = .{ .seed = 1 }, .wait_ms_min = 10, .wait_ms_max = 10 },
        .{ .options = .{ .seed = 1, .wait_early = .always }, .wait_ms_min = 0, .wait_ms_max = 9 },
        .{ .options = .{ .seed = 1, .wait_late = .always }, .wait_ms_min = 11, .wait_ms_max = 11 },
        .{
            .options = .{ .seed = 1, .clock_jump = .always },
            .wait_ms_min = 10 + constants.tick_ms,
            .wait_ms_max = 10 + 10 * std.time.ms_per_s,
        },
    };
    for (cases) |case| {
        var io = IO.init(&.{}, case.options);
        defer io.deinit();
        const start_ms = io.readClockMs();
        io.submitAndWait(10);
        try testing.expect(io.readClockMs() - start_ms >= case.wait_ms_min);
        try testing.expect(io.readClockMs() - start_ms <= case.wait_ms_max);
    }
}

test "IO.submitAndWait when the wait ends early" {
    const options: Options = .{ .seed = 1, .read_slow = .always, .wait_early = .always };
    var io, const fd = testOpen(&test_files, options);
    defer testClose(&io, fd);

    // The wait ends before the read is ready, so the read is not done.
    const start_ms = io.readClockMs();
    var buffer: [1]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    io.requests[0].ready_ms = start_ms + 10;
    io.submitAndWait(constants.tick_ms);
    try testing.expect(io.readClockMs() < start_ms + 10);
    try testing.expectEqual(null, io.take());
}

test "IO.submitAndWait when completions come out of order" {
    // The shuffled order is what seed 1 gives.
    const cases = [_]struct { completion_shuffle: Chance, slots: [8]u16 }{
        .{ .completion_shuffle = .never, .slots = .{ 0, 1, 2, 3, 4, 5, 6, 7 } },
        .{ .completion_shuffle = .always, .slots = .{ 3, 1, 2, 5, 0, 7, 4, 6 } },
    };
    for (cases) |case| {
        const options: Options = .{ .seed = 1, .completion_shuffle = case.completion_shuffle };
        var io, const fd = testOpen(&test_files, options);
        defer testClose(&io, fd);

        // A completion from an earlier call stays first.
        var earlier_buffer: [1]u8 = undefined;
        io.queueRead(.{ .operation = .file_read, .slot = 8 }, fd, &earlier_buffer);
        io.submit();
        // The reads are done at once, so the call does not wait.
        var buffers: [8][1]u8 = undefined;
        for (&buffers, 0..) |*buffer, slot| {
            io.queueRead(.{ .operation = .file_read, .slot = @intCast(slot) }, fd, buffer);
        }
        io.submitAndWait(constants.tick_ms);
        try testing.expectEqual(8, io.take().?.user_data.slot);
        for (case.slots) |slot| try testing.expectEqual(slot, io.take().?.user_data.slot);
        try testing.expectEqual(null, io.take());
    }
}

test "IO.submitAndWait when the file changes before the read is done" {
    const cases = [_]struct { contents: ?[]const u8, replace_count: u32, result: i32 }{
        // An open file reads the new contents.
        .{ .contents = "wxyz", .replace_count = 0, .result = 4 },
        // A removed file fails to read.
        .{ .contents = null, .replace_count = 0, .result = result_gone },
        // A replaced file fails to read.
        .{ .contents = "wxyz", .replace_count = 1, .result = result_gone },
    };
    for (cases) |case| {
        var files = [_]FakeFile{.{ .path = "/proc/loadavg", .contents = "abc" }};
        var io, const fd = testOpen(&files, .{ .seed = 1, .read_slow = .always });
        defer testClose(&io, fd);

        var buffer: [8]u8 = undefined;
        io.queueRead(.{ .operation = .file_read }, fd, &buffer);
        io.submit();
        files[0].contents = case.contents;
        files[0].replace_count = case.replace_count;
        io.submitAndWait(constants.tick_ms);
        io.submitAndWait(constants.tick_ms);
        try testing.expectEqual(case.result, io.take().?.result);
        if (case.result > 0) try testing.expectEqualStrings("wxyz", buffer[0..4]);
    }
}

test "IO.take" {
    const files = [_]FakeFile{.{ .path = "/proc/loadavg", .contents = "abc" }};
    var io, const fd = testOpen(&files, .{ .seed = 1 });
    defer testClose(&io, fd);

    try testing.expectEqual(null, io.take());
    const user_data: UserData = .{ .operation = .file_read, .slot = 7, .generation = 9 };
    var buffer: [8]u8 = undefined;
    io.queueRead(user_data, fd, &buffer);
    io.submit();
    try testing.expectEqual(Completion{ .user_data = user_data, .result = 3 }, io.take().?);
    try testing.expectEqual(null, io.take());
}

test "IO.take when the file changes after the read is done" {
    var files = [_]FakeFile{.{ .path = "/proc/loadavg", .contents = "abc" }};
    var io, const fd = testOpen(&files, .{ .seed = 1 });
    defer testClose(&io, fd);

    var buffer: [8]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    files[0].contents = "wxyz";
    files[0].replace_count = 1;
    // The bytes and the result stay.
    try testing.expectEqual(3, io.take().?.result);
    try testing.expectEqualStrings("abc", buffer[0..3]);
}

test "IO.take when two reads copy different contents" {
    var files = [_]FakeFile{.{ .path = "/proc/loadavg", .contents = "abc" }};
    var io, const fd = testOpen(&files, .{ .seed = 1 });
    defer testClose(&io, fd);

    var buffers: [2][8]u8 = undefined;
    io.queueRead(.{ .operation = .file_read, .slot = 0 }, fd, &buffers[0]);
    io.submit();
    files[0].contents = "wxyz";
    io.queueRead(.{ .operation = .file_read, .slot = 1 }, fd, &buffers[1]);
    io.submit();
    try testing.expectEqual(3, io.take().?.result);
    try testing.expectEqualStrings("abc", buffers[0][0..3]);
    try testing.expectEqual(4, io.take().?.result);
    try testing.expectEqualStrings("wxyz", buffers[1][0..4]);
}

test "IO.open" {
    var io = IO.init(&test_files, .{ .seed = 1 });
    defer io.deinit();
    // One path opened twice gives two numbers, lowest first.
    const first_fd = io.open("/proc/loadavg").?;
    defer io.close(first_fd);
    const second_fd = io.open("/proc/loadavg").?;
    defer io.close(second_fd);
    try testing.expectEqual(fd_min, first_fd);
    try testing.expectEqual(fd_min + 1, second_fd);
    var buffer: [1]u8 = undefined;
    try testing.expectEqual(1, io.read(second_fd, &buffer));
}

test "IO.open when 256 files are open" {
    var io = IO.init(&test_files, .{ .seed = 1 });
    defer io.deinit();
    // This is the most `open` allows.
    var fds: [open_file_count_max]i32 = undefined;
    for (&fds, 0..) |*fd, index| {
        fd.* = io.open("/proc/loadavg").?;
        try testing.expectEqual(fd_min + index, @as(usize, @intCast(fd.*)));
    }
    var buffer: [1]u8 = undefined;
    try testing.expectEqual(1, io.read(fds[fds.len - 1], &buffer));
    for (fds) |fd| io.close(fd);
}

test "IO.open when the file is missing" {
    const files = [_]FakeFile{
        .{ .path = "/proc/loadavg", .contents = "1" },
        .{ .path = "/proc/stat", .contents = null },
    };
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    // The path must match exactly.
    try testing.expectEqual(null, io.open("/proc/load"));
    try testing.expectEqual(null, io.open("/proc/loadavg2"));
    try testing.expectEqual(null, io.open("/proc/stat"));
}

test "IO.open when the file is replaced" {
    var files = [_]FakeFile{.{ .path = "/proc/loadavg", .contents = "abc" }};
    var io, const old_fd = testOpen(&files, .{ .seed = 1 });
    defer testClose(&io, old_fd);

    files[0].contents = "wxyz";
    files[0].replace_count = 1;
    // The old number fails to read, and a new open reads the new file.
    var buffer: [8]u8 = undefined;
    try testing.expectEqual(null, io.read(old_fd, &buffer));
    const new_fd = io.open("/proc/loadavg").?;
    defer io.close(new_fd);
    try testing.expectEqual(4, io.read(new_fd, &buffer));
}

test "IO.openSocket" {
    var io, const file_fd = testOpen(&test_files, .{ .seed = 1 });
    defer testClose(&io, file_fd);
    // Files and the socket share the numbers.
    const fd = io.openSocket().?;
    try testing.expectEqual(file_fd + 1, fd);
    io.close(fd);
    const stat_fd = io.open("/proc/stat").?;
    try testing.expectEqual(fd, stat_fd);
    io.close(stat_fd);
    io.options.socket_fail = .always;
    try testing.expectEqual(null, io.openSocket());
    try testing.expectEqual(null, io.socket);
}

test "IO.close" {
    var io = IO.init(&test_files, .{ .seed = 1 });
    defer io.deinit();
    const first_fd = io.open("/proc/loadavg").?;
    const second_fd = io.open("/proc/loadavg").?;
    defer io.close(second_fd);
    io.close(first_fd);
    // A closed number is given again, while the other stays open.
    const stat_fd = io.open("/proc/stat").?;
    defer io.close(stat_fd);
    try testing.expectEqual(first_fd, stat_fd);
    var buffer: [8]u8 = undefined;
    try testing.expectEqual(3, io.read(stat_fd, &buffer));
    try testing.expectEqual(1, io.read(second_fd, &buffer));
}

test "IO.close when a read is running" {
    var io = IO.init(&test_files, .{ .seed = 1, .read_slow = .always });
    defer io.deinit();

    // A read the kernel took keeps its file after a close, as in Linux.
    const fd = io.open("/proc/loadavg").?;
    var buffer: [1]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    io.close(fd);
    // An inotify instance can get the number, and its close leaves the file read alone.
    try testing.expectEqual(fd, io.openInotify("/proc/stat").?);
    io.close(fd);
    io.submitAndWait(constants.tick_ms);
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(1, io.take().?.result);
}

test "IO.close when the socket is connected" {
    var io = IO.init(&test_files, .{ .seed = 1 });
    defer io.deinit();
    io.server = .{ .response = "ab", .end = .{ .size = 2, .reset = false } };
    const fd = try testConnect(&io);
    var buffer: [8]u8 = undefined;
    try testing.expectEqual(test_request_size, testSend(&io, fd));
    try testing.expectEqual(2, testReceive(&io, fd, &buffer));
    try testing.expectEqual(0, testReceive(&io, fd, &buffer));

    // The number is free again, and another socket may open.
    io.close(fd);
    try testing.expectEqual(null, io.socket);
    const stat_fd = io.open("/proc/stat").?;
    try testing.expectEqual(fd, stat_fd);
    defer io.close(stat_fd);
    const fd_next = try testConnect(&io);
    defer io.close(fd_next);
    try testing.expectEqual(fd + 1, fd_next);
    // The new connection starts with no bytes and no end.
    try testing.expectEqual(test_request_size, testSend(&io, fd_next));
    try testing.expectEqual(2, testReceive(&io, fd_next, &buffer));
}

test "IO.read" {
    // The buffer holds 4 bytes.
    const cases = [_]struct { contents: []const u8, size: usize }{
        .{ .contents = "", .size = 0 },
        .{ .contents = "abc", .size = 3 },
        .{ .contents = "abcd", .size = 4 },
        .{ .contents = "abcde", .size = 4 },
    };
    for (cases) |case| {
        const files = [_]FakeFile{.{ .path = "/proc/loadavg", .contents = case.contents }};
        var io, const fd = testOpen(&files, .{ .seed = 1 });
        defer testClose(&io, fd);

        var buffer: [4]u8 = undefined;
        try testing.expectEqual(case.size, io.read(fd, &buffer));
        try testing.expectEqualStrings(case.contents[0..case.size], buffer[0..case.size]);
    }
}

test "IO.read when the file changes" {
    const cases = [_]struct { contents: ?[]const u8, replace_count: u32, size: ?usize }{
        // An open file reads the new contents.
        .{ .contents = "wxyz", .replace_count = 0, .size = 4 },
        // A removed file fails to read.
        .{ .contents = null, .replace_count = 0, .size = null },
        // A replaced file fails to read.
        .{ .contents = "wxyz", .replace_count = 1, .size = null },
    };
    for (cases) |case| {
        var files = [_]FakeFile{.{ .path = "/proc/loadavg", .contents = "abc" }};
        var io, const fd = testOpen(&files, .{ .seed = 1 });
        defer testClose(&io, fd);

        files[0].contents = case.contents;
        files[0].replace_count = case.replace_count;
        var buffer: [8]u8 = undefined;
        try testing.expectEqual(case.size, io.read(fd, &buffer));
    }
}

/// This is the overflow event, a header with no name.
const test_overflow = std.mem.toBytes(linux.inotify_event{
    .wd = -1,
    .mask = linux.IN.Q_OVERFLOW,
    .cookie = 0,
    .len = 0,
});

/// This returns the event of a folder made in the watched folder.
fn buildCreatedEvent(comptime name: []const u8) []const u8 {
    comptime {
        const name_size = std.mem.alignForward(usize, name.len + 1, 16);
        const event: linux.inotify_event = .{
            .wd = 1,
            .mask = linux.IN.CREATE | linux.IN.ISDIR,
            .cookie = 0,
            .len = name_size,
        };
        const padding: [name_size - name.len]u8 = @splat(0);
        const bytes = std.mem.toBytes(event) ++ name[0..name.len].* ++ padding;
        return &bytes;
    }
}

/// This checks that a completed inotify read gave exactly `events`.
fn expectEvents(comptime events: []const u8, completion: Completion, buffer: []const u8) !void {
    try testing.expectEqual(@as(i32, events.len), completion.result);
    try testing.expectEqualSlices(u8, events, buffer[0..events.len]);
}

/// This queues an inotify read, submits it and takes its completion, if it is done.
fn testReadInotify(io: *IO, fd: i32, buffer: []u8) ?Completion {
    io.queueRead(.{ .operation = .inotify_read }, fd, buffer);
    io.submit();
    return io.take();
}

test "IO.openInotify" {
    var files = [_]FakeFile{
        .{ .path = "/proc/loadavg", .contents = "1" },
        .{ .path = "/", .contents = "" },
        .{ .path = "/a.service", .contents = null },
        .{ .path = "/b.service", .contents = "" },
        .{ .path = "/b.service/cpu.stat", .contents = null },
    };
    var io = IO.init(&files, .{ .seed = 1 });
    try testing.expectEqual(null, io.openInotify("/a.service"));
    try testing.expectEqual(null, io.openInotify("/other"));
    const fd = io.openInotify("/").?;

    var buffer: [64]u8 = undefined;
    io.queueRead(.{ .operation = .inotify_read }, fd, &buffer);
    const start_ms = io.readClockMs();
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(start_ms + constants.tick_ms, io.readClockMs());
    try testing.expectEqual(null, io.take());
    files[4].contents = "";
    io.submit();
    try testing.expectEqual(null, io.take());
    files[4].contents = null;
    files[3].contents = null;
    io.submit();
    try testing.expectEqual(null, io.take());
    const loadavg_fd = io.open("/proc/loadavg").?;
    var loadavg_buffer: [8]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, loadavg_fd, &loadavg_buffer);
    io.submit();
    try testing.expectEqual(1, io.take().?.result);
    files[2].contents = "";
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(start_ms + constants.tick_ms, io.readClockMs());
    try expectEvents(comptime buildCreatedEvent("a.service"), io.take().?, &buffer);
    io.close(loadavg_fd);
    io.close(fd);
    io.deinit();
}

test "IO.openInotify when a folder is made again" {
    var files = [_]FakeFile{
        .{ .path = "/slice", .contents = "" },
        .{ .path = "/slice/abcdefghijklmno", .contents = "" },
        .{ .path = "/slice/abcdefghijklmnop", .contents = null },
        .{ .path = "/slicex", .contents = "" },
        .{ .path = "/slicex/a", .contents = null },
    };
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    const fd = io.openInotify("/slice").?;
    defer io.close(fd);
    const first = comptime buildCreatedEvent("abcdefghijklmno");
    const second = comptime buildCreatedEvent("abcdefghijklmnop");
    comptime assert(first.len == 32);
    comptime assert(second.len == 48);
    var buffer: [32 + 48]u8 = undefined;

    // An event equal to the last one merges with it.
    files[1].replace_count += 1;
    io.submit();
    files[1].replace_count += 1;
    io.submit();
    files[2].contents = "";
    files[4].contents = "";
    io.submit();
    files[1].replace_count += 1;
    // The queued event keeps the old name.
    files[2].path = "/slice/qrstuvwxyzabcdef";
    const too_small = testReadInotify(&io, fd, buffer[0..31]).?;
    try testing.expectEqual(-@as(i32, @backingInt(linux.E.INVAL)), too_small.result);
    try expectEvents(first, testReadInotify(&io, fd, buffer[0..32]).?, &buffer);
    try expectEvents(second, testReadInotify(&io, fd, buffer[0 .. 48 + 32 - 1]).?, &buffer);
    files[2].replace_count += 1;
    const third = comptime buildCreatedEvent("qrstuvwxyzabcdef");
    try expectEvents(first ++ third, testReadInotify(&io, fd, &buffer).?, &buffer);
}

test "IO.openInotify when the queue overflows" {
    var files = [_]FakeFile{
        .{ .path = "/slice", .contents = "" },
        .{ .path = "/slice/0", .contents = null },
        .{ .path = "/slice/1", .contents = null },
        .{ .path = "/slice/2", .contents = null },
        .{ .path = "/slice/3", .contents = null },
    };
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    const fd = io.openInotify("/slice").?;
    defer io.close(fd);
    const events_four = comptime buildCreatedEvent("0") ++ buildCreatedEvent("1") ++
        buildCreatedEvent("2") ++ buildCreatedEvent("3");
    var buffer: [5 * 32]u8 = undefined;

    // Linux checks the limit before merging equal events (`fs/notify/notification.c`).
    for (files[1..]) |*file| file.contents = "";
    io.submit();
    files[4].replace_count += 1;
    const events_overflow = events_four ++ test_overflow;
    try expectEvents(events_overflow, testReadInotify(&io, fd, &buffer).?, &buffer);

    // The unread overflow event still counts toward the limit.
    for (files[1..]) |*file| file.replace_count += 1;
    io.submit();
    files[4].replace_count += 1;
    io.submit();
    const events_two = comptime buildCreatedEvent("0") ++ buildCreatedEvent("1");
    try expectEvents(events_two, testReadInotify(&io, fd, buffer[0..64]).?, &buffer);
    files[1].replace_count += 1;
    io.submit();
    files[2].replace_count += 1;
    const events_after = comptime buildCreatedEvent("2") ++ buildCreatedEvent("3") ++
        test_overflow ++ buildCreatedEvent("0");
    try expectEvents(events_after, testReadInotify(&io, fd, &buffer).?, &buffer);
}

test "IO.openInotify when the instance is closed" {
    var files = [_]FakeFile{
        .{ .path = "/slice", .contents = "" },
        .{ .path = "/slice/a", .contents = null },
    };
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    var buffer: [32]u8 = undefined;
    const fd = io.openInotify("/slice").?;
    io.queueRead(.{ .operation = .inotify_read }, fd, &buffer);
    files[1].contents = "";
    io.submit();
    files[1].replace_count += 1;
    io.submit();
    try testing.expectEqual(1, io.inotify.?.event_count);
    io.close(fd);
    try testing.expect(io.inotify == null);
    try expectEvents(comptime buildCreatedEvent("a"), io.take().?, &buffer);
}

test "IO.deinit when an inotify read runs" {
    var files = [_]FakeFile{.{ .path = "/slice", .contents = "" }};
    var io = IO.init(&files, .{ .seed = 1 });
    var buffer: [32]u8 = undefined;
    const fd = io.openInotify("/slice").?;
    io.queueRead(.{ .operation = .inotify_read }, fd, &buffer);
    io.submit();
    try testing.expectEqual(1, io.running_count);
    io.deinit();
}

/// This returns the set of the signals.
fn buildSignals(signals: []const linux.SIG) linux.sigset_t {
    var set = linux.sigemptyset();
    for (signals) |signal| linux.sigaddset(&set, signal);
    return set;
}

/// This returns the record that a signalfd read gives for the signal.
fn buildSignalRecord(signal: linux.SIG) [signal_record_size]u8 {
    var record = std.mem.zeroes(linux.signalfd_siginfo);
    record.signo = @backingInt(signal);
    return std.mem.toBytes(record);
}

/// This queues a read, submits it and takes its completion, if it is done.
fn testRead(io: *IO, fd: i32, buffer: []u8) ?Completion {
    io.queueRead(.{ .operation = .file_read }, fd, buffer);
    io.submit();
    return io.take();
}

test "IO.openSignalfd" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    const fd = io.openSignalfd(buildSignals(&.{.WINCH})).?;
    defer io.close(fd);

    var buffer: [signal_record_size]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    const start_ms = io.readClockMs();
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(start_ms + constants.tick_ms, io.readClockMs());
    try testing.expectEqual(null, io.take());
    linux.sigaddset(&io.signals_pending, .WINCH);
    io.submit();
    try testing.expectEqual(signal_record_size, io.take().?.result);
    try testing.expectEqualSlices(u8, &buildSignalRecord(.WINCH), &buffer);
    try testing.expectEqual(linux.sigemptyset(), io.signals_pending);
}

test "IO.openSignalfd when the signal is sent before the read" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    const fd = io.openSignalfd(buildSignals(&.{.WINCH})).?;
    defer io.close(fd);

    linux.sigaddset(&io.signals_pending, .WINCH);
    var buffer: [signal_record_size]u8 = undefined;
    try testing.expectEqual(signal_record_size, testRead(&io, fd, &buffer).?.result);
    try testing.expectEqualSlices(u8, &buildSignalRecord(.WINCH), &buffer);
}

test "IO.openSignalfd when several signals wait" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    const fd = io.openSignalfd(buildSignals(&.{ .URG, .WINCH })).?;
    defer io.close(fd);

    io.signals_pending = buildSignals(&.{ .URG, .WINCH });
    var buffer: [2 * signal_record_size]u8 = undefined;
    try testing.expectEqual(2 * signal_record_size, testRead(&io, fd, &buffer).?.result);
    const records = buildSignalRecord(.URG) ++ buildSignalRecord(.WINCH);
    try testing.expectEqualSlices(u8, &records, &buffer);
}

test "IO.openSignalfd when more signals wait than fit" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    const fd = io.openSignalfd(buildSignals(&.{ .URG, .WINCH })).?;
    defer io.close(fd);

    io.signals_pending = buildSignals(&.{ .URG, .WINCH });
    // A buffer 1 byte short of two records gets only the first.
    var buffer: [2 * signal_record_size - 1]u8 = undefined;
    try testing.expectEqual(signal_record_size, testRead(&io, fd, &buffer).?.result);
    try testing.expectEqualSlices(u8, &buildSignalRecord(.URG), buffer[0..signal_record_size]);
    try testing.expectEqual(signal_record_size, testRead(&io, fd, &buffer).?.result);
    try testing.expectEqualSlices(u8, &buildSignalRecord(.WINCH), buffer[0..signal_record_size]);
}

test "IO.openSignalfd when the buffer is too small" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    const fd = io.openSignalfd(buildSignals(&.{.WINCH})).?;
    defer io.close(fd);

    linux.sigaddset(&io.signals_pending, .WINCH);
    var buffer: [signal_record_size]u8 = undefined;
    const too_small = testRead(&io, fd, buffer[0 .. signal_record_size - 1]).?;
    try testing.expectEqual(result_too_small, too_small.result);
    // The signal stays for the next read.
    try testing.expectEqual(signal_record_size, testRead(&io, fd, &buffer).?.result);
    try testing.expectEqualSlices(u8, &buildSignalRecord(.WINCH), &buffer);
}

test "IO.openSignalfd when the open fails" {
    var io = IO.init(&.{}, .{ .seed = 1, .signalfd_open_fail = true });
    defer io.deinit();

    try testing.expectEqual(null, io.openSignalfd(buildSignals(&.{.WINCH})));
    try testing.expectEqual(null, io.signalfd_mask);
}

test "IO.openSignalfd when the signalfd is closed" {
    var io = IO.init(&test_files, .{ .seed = 1 });
    defer io.deinit();
    const fd = io.openSignalfd(buildSignals(&.{.WINCH})).?;

    // The number is free again, and another signalfd may open.
    io.close(fd);
    try testing.expectEqual(null, io.signalfd_mask);
    const loadavg_fd = io.open("/proc/loadavg").?;
    defer io.close(loadavg_fd);
    try testing.expectEqual(fd, loadavg_fd);
    const fd_next = io.openSignalfd(buildSignals(&.{.URG})).?;
    defer io.close(fd_next);
    try testing.expectEqual(buildSignals(&.{.URG}), io.signalfd_mask);
}

test "IO.openSignalfd when a signal waits from before a close" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    const fd_closed = io.openSignalfd(buildSignals(&.{.URG})).?;
    linux.sigaddset(&io.signals_pending, .URG);
    io.close(fd_closed);
    // Like Linux, the close leaves the signal blocked and pending.
    io.submit();

    const fd = io.openSignalfd(buildSignals(&.{.URG})).?;
    defer io.close(fd);
    var buffer: [signal_record_size]u8 = undefined;
    try testing.expectEqual(signal_record_size, testRead(&io, fd, &buffer).?.result);
    try testing.expectEqualSlices(u8, &buildSignalRecord(.URG), &buffer);
}

test "IO.deinit when a signalfd read runs" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    var buffer: [signal_record_size]u8 = undefined;
    const fd = io.openSignalfd(buildSignals(&.{.WINCH})).?;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    try testing.expectEqual(1, io.running_count);
    io.deinit();
}

test "IO.deinit when an inotify read and a signalfd read run" {
    var files = [_]FakeFile{.{ .path = "/slice", .contents = "" }};
    var io = IO.init(&files, .{ .seed = 1 });
    var inotify_buffer: [32]u8 = undefined;
    const inotify_fd = io.openInotify("/slice").?;
    io.queueRead(.{ .operation = .inotify_read }, inotify_fd, &inotify_buffer);
    var signal_buffer: [signal_record_size]u8 = undefined;
    const signalfd = io.openSignalfd(buildSignals(&.{.WINCH})).?;
    io.queueRead(.{ .operation = .file_read }, signalfd, &signal_buffer);
    io.submit();
    try testing.expectEqual(2, io.running_count);
    io.deinit();
}

test "IO.readDeviceNumber" {
    const device_number: DeviceNumber = .{ .major = 259, .minor = 3 };
    const files = [_]FakeFile{
        .{ .path = "/dev/triedb", .contents = "", .device_number = device_number },
        .{ .path = "/dev/null", .contents = "" },
        .{ .path = "/dev/gone", .contents = null, .device_number = device_number },
    };
    var io = IO.init(&files, .{ .seed = 1 });
    defer io.deinit();
    try testing.expectEqual(device_number, io.readDeviceNumber("/dev/triedb"));
    // A file that is not a block device, a removed one and a missing one give `null`.
    try testing.expectEqual(null, io.readDeviceNumber("/dev/null"));
    try testing.expectEqual(null, io.readDeviceNumber("/dev/gone"));
    try testing.expectEqual(null, io.readDeviceNumber("/dev/other"));
    // The path must match exactly.
    try testing.expectEqual(null, io.readDeviceNumber("/dev/trie"));
    try testing.expectEqual(null, io.readDeviceNumber("/dev/triedb2"));
}

test "IO.readCpuid" {
    const zeros: CpuidRegisters = .{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 };
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    try testing.expectEqual(zeros, io.readCpuid(0x80000000));
    // This is the most rows the table allows.
    var leaves: [cpuid_leaf_count_max]FakeCpuidLeaf = undefined;
    for (&leaves, 0..) |*leaf, index| {
        const value: u32 = @intCast(index + 1);
        leaf.* = .{
            .leaf = @intCast(index),
            .registers = .{ .eax = value, .ebx = value, .ecx = value, .edx = value },
        };
    }
    io.cpuid_leaves = &leaves;
    try testing.expectEqual(leaves[0].registers, io.readCpuid(0));
    try testing.expectEqual(leaves[leaves.len - 1].registers, io.readCpuid(leaves.len - 1));
    try testing.expectEqual(zeros, io.readCpuid(leaves.len));
}

test "IO.readClockMs" {
    var io, const fd = testOpen(&test_files, .{ .seed = 1 });
    defer testClose(&io, fd);

    // Only a wait moves the clock.
    const start_ms = io.readClockMs();
    var buffer: [1]u8 = undefined;
    try testing.expectEqual(1, io.read(fd, &buffer));
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    try testing.expectEqual(start_ms, io.readClockMs());
    try testing.expectEqual(1, io.take().?.result);
}

/// This makes a fake kernel with the terminal and opens it.
fn testOpenTerminal(terminal: FakeTerminal, options: Options) struct { io: IO, fd: i32 } {
    var io = IO.init(&.{}, options);
    io.terminal = terminal;
    const fd = io.openTerminal().?;
    return .{ .io = io, .fd = fd };
}

test "IO.openTerminal" {
    var io = IO.init(&test_files, .{ .seed = 1 });
    defer io.deinit();
    io.terminal = .{};

    // Files and the terminal share the numbers.
    const file_fd = io.open("/proc/loadavg").?;
    defer io.close(file_fd);
    const fd = io.openTerminal().?;
    defer io.close(fd);
    try testing.expectEqual(file_fd + 1, fd);
}

test "IO.openTerminal when the process has no terminal" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();

    try testing.expectEqual(null, io.openTerminal());
}

test "IO.openTerminal when the terminal hangs up" {
    var io = IO.init(&.{}, .{ .seed = 1 });
    defer io.deinit();
    io.terminal = .{ .is_hung_up = true };

    try testing.expectEqual(null, io.openTerminal());
}

test "IO.readDimensions" {
    var opened = testOpenTerminal(.{}, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    const dimensions_default: Dimensions = .{ .row_count = 24, .column_count = 80 };
    try testing.expectEqual(dimensions_default, io.readDimensions(fd));
    const dimensions: Dimensions = .{ .row_count = 50, .column_count = 132 };
    io.terminal.?.dimensions = dimensions;
    try testing.expectEqual(dimensions, io.readDimensions(fd));
}

test "IO.readDimensions when the terminal hangs up" {
    var opened = testOpenTerminal(.{}, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    io.terminal.?.is_hung_up = true;
    try testing.expectEqual(null, io.readDimensions(fd));
}

test "IO.readForeground" {
    var opened = testOpenTerminal(.{}, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    try testing.expectEqual(true, io.readForeground(fd));
}

test "IO.readForeground when another group is in the foreground" {
    var opened = testOpenTerminal(.{}, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    io.terminal.?.is_foreground = false;
    try testing.expectEqual(false, io.readForeground(fd));
}

test "IO.readForeground when the terminal hangs up" {
    var opened = testOpenTerminal(.{}, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    io.terminal.?.is_hung_up = true;
    try testing.expectEqual(null, io.readForeground(fd));
}

test "IO.readForeground when the terminal hangs up after two calls" {
    var opened = testOpenTerminal(.{ .call_count_before_hang_up = 2 }, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    for (0..2) |_| try testing.expectEqual(true, io.readForeground(fd));
    try testing.expectEqual(null, io.readForeground(fd));
    try testing.expect(io.terminal.?.is_hung_up);
}

test "IO.readTermios" {
    var termios = std.mem.zeroes(linux.termios);
    termios.lflag.ICANON = true;
    var opened = testOpenTerminal(.{ .termios = termios }, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    try testing.expectEqual(termios, io.readTermios(fd));
}

test "IO.readTermios when the terminal hangs up" {
    var opened = testOpenTerminal(.{}, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    io.terminal.?.is_hung_up = true;
    try testing.expectEqual(null, io.readTermios(fd));
}

test "IO.writeTermios" {
    var opened = testOpenTerminal(.{}, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    var termios = std.mem.zeroes(linux.termios);
    termios.lflag.ECHO = true;
    io.writeTermios(fd, termios);
    try testing.expectEqual(termios, io.readTermios(fd));
}

test "IO.writeTermios when the terminal hangs up" {
    var opened = testOpenTerminal(.{}, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    io.terminal.?.is_hung_up = true;
    var termios = std.mem.zeroes(linux.termios);
    termios.lflag.ECHO = true;
    io.writeTermios(fd, termios);
    try testing.expectEqual(std.mem.zeroes(linux.termios), io.terminal.?.termios);
}

test "IO.discardTerminalOutput" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    var opened = testOpenTerminal(.{ .output = &output }, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    // A discard cannot undo a write.
    try testing.expectEqual(2, io.writeTerminal(fd, "ab"));
    io.discardTerminalOutput(fd);
    try testing.expectEqualStrings("ab", output.buffered());
}

test "IO.writeTerminal" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    var opened = testOpenTerminal(.{ .output = &output }, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    try testing.expectEqual(3, io.writeTerminal(fd, "abc"));
    try testing.expectEqualStrings("abc", output.buffered());
}

test "IO.writeTerminal when the write is short" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    const options: Options = .{ .seed = 1, .write_short = .always };
    var opened = testOpenTerminal(.{ .output = &output }, options);
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    // A short write takes the first bytes, at least one.
    const size = io.writeTerminal(fd, "abc").?;
    try testing.expect(size >= 1);
    try testing.expect(size < 3);
    try testing.expectEqualStrings("abc"[0..size], output.buffered());
}

test "IO.writeTerminal when the write is short and has one byte" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    const options: Options = .{ .seed = 1, .write_short = .always };
    var opened = testOpenTerminal(.{ .output = &output }, options);
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    // A single byte is always whole.
    try testing.expectEqual(1, io.writeTerminal(fd, "a"));
    try testing.expectEqualStrings("a", output.buffered());
}

test "IO.writeTerminal when the write fails" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    const options: Options = .{ .seed = 1, .write_fail = .always };
    var opened = testOpenTerminal(.{ .output = &output }, options);
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    try testing.expectEqual(null, io.writeTerminal(fd, "abc"));
    try testing.expectEqualStrings("", output.buffered());
}

test "IO.writeTerminal when the terminal hangs up" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    var opened = testOpenTerminal(.{ .output = &output }, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    io.terminal.?.is_hung_up = true;
    try testing.expectEqual(null, io.writeTerminal(fd, "abc"));
    try testing.expectEqualStrings("", output.buffered());
}

test "IO.writeTerminal when the terminal records its calls" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    var call_buffer: [8]TerminalCall = undefined;
    var calls: std.ArrayList(TerminalCall) = .initBuffer(&call_buffer);
    const terminal: FakeTerminal = .{ .output = &output, .calls = &calls };
    var opened = testOpenTerminal(terminal, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    // Only calls that change the terminal count, also after a hang up.
    _ = io.readTermios(fd);
    io.writeTermios(fd, std.mem.zeroes(linux.termios));
    _ = io.writeTerminal(fd, "a");
    io.terminal.?.is_hung_up = true;
    io.discardTerminalOutput(fd);
    io.cancelSync(fd);
    const expected = [_]TerminalCall{
        .write_termios,
        .write_terminal,
        .discard_terminal_output,
        .cancel_sync,
    };
    try testing.expectEqualSlices(TerminalCall, &expected, calls.items);
}

test "IO.queueRead when the file is a terminal" {
    var opened = testOpenTerminal(.{}, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    var buffer: [4]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(null, io.take());
    io.terminal.?.input = "q";
    io.submit();
    try testing.expectEqual(1, io.take().?.result);
    try testing.expectEqualSlices(u8, "q" ++ @as([3]u8, @splat(junk)), &buffer);
    try testing.expectEqualStrings("", io.terminal.?.input);
}

test "IO.queueRead when bytes wait on the terminal" {
    // A read takes at most the 4 bytes of its buffer.
    const cases = [_]struct { input: []const u8, size: i32 }{
        .{ .input = "abc", .size = 3 },
        .{ .input = "abcd", .size = 4 },
        .{ .input = "abcde", .size = 4 },
    };
    for (cases) |case| {
        var opened = testOpenTerminal(.{ .input = case.input }, .{ .seed = 1 });
        const io = &opened.io;
        const fd = opened.fd;
        defer testClose(io, fd);

        var buffer: [4]u8 = undefined;
        try testing.expectEqual(case.size, testRead(io, fd, &buffer).?.result);
        const size: usize = @intCast(case.size);
        try testing.expectEqualStrings(case.input[0..size], buffer[0..size]);
        try testing.expectEqualStrings(case.input[size..], io.terminal.?.input);
    }
}

test "IO.queueRead when the terminal hangs up" {
    var opened = testOpenTerminal(.{}, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    var buffer: [4]u8 = undefined;
    try testing.expectEqual(null, testRead(io, fd, &buffer));
    io.terminal.?.is_hung_up = true;
    io.submit();
    try testing.expectEqual(0, io.take().?.result);
}

test "IO.queueRead when the terminal hangs up in the background" {
    var opened = testOpenTerminal(.{ .is_foreground = false }, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    // A hang up comes before the background check, so the read gives 0 at the submit.
    io.terminal.?.is_hung_up = true;
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(0, testRead(io, fd, &buffer).?.result);
}

test "IO.queueRead when the terminal is in the background" {
    // The read fails at the submit and leaves the bytes.
    for ([_][]const u8{ "", "q" }) |input| {
        const terminal: FakeTerminal = .{ .is_foreground = false, .input = input };
        var opened = testOpenTerminal(terminal, .{ .seed = 1 });
        const io = &opened.io;
        const fd = opened.fd;
        defer testClose(io, fd);

        var buffer: [4]u8 = undefined;
        try testing.expectEqual(result_io_error, testRead(io, fd, &buffer).?.result);
        try testing.expectEqualStrings(input, io.terminal.?.input);
    }
}

test "IO.queueRead when the terminal goes to the background during the read" {
    var opened = testOpenTerminal(.{}, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    var buffer: [4]u8 = undefined;
    try testing.expectEqual(null, testRead(io, fd, &buffer));
    // In the background the read waits for bytes, then fails and leaves them.
    io.terminal.?.is_foreground = false;
    io.submit();
    try testing.expectEqual(null, io.take());
    io.terminal.?.input = "q";
    io.submit();
    try testing.expectEqual(result_io_error, io.take().?.result);
    try testing.expectEqualStrings("q", io.terminal.?.input);
}

test "IO.queueRead when the terminal read ends without a byte" {
    // A read that would wait ends at once.
    // A waiting byte is still read.
    const cases = [_]struct { input: []const u8, result: i32 }{
        .{ .input = "", .result = result_again },
        .{ .input = "q", .result = 1 },
    };
    for (cases) |case| {
        const options: Options = .{ .seed = 1, .terminal_again = .always };
        var opened = testOpenTerminal(.{ .input = case.input }, options);
        const io = &opened.io;
        const fd = opened.fd;
        defer testClose(io, fd);

        var buffer: [4]u8 = undefined;
        try testing.expectEqual(case.result, testRead(io, fd, &buffer).?.result);
    }
}

test "IO.queueWrite when the file is a terminal" {
    // With `TOSTOP` off a background write works (`n_tty_write` in `drivers/tty/n_tty.c`).
    for ([_]bool{ true, false }) |is_foreground| {
        var buffer: [8]u8 = undefined;
        var output: std.Io.Writer = .fixed(&buffer);
        const terminal: FakeTerminal = .{ .is_foreground = is_foreground, .output = &output };
        var opened = testOpenTerminal(terminal, .{ .seed = 1 });
        const io = &opened.io;
        const fd = opened.fd;
        defer testClose(io, fd);

        try testing.expectEqual(3, try testWrite(io, fd, "abc"));
        try testing.expectEqualStrings("abc", output.buffered());
    }
}

test "IO.queueWrite when the terminal write is short" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    const options: Options = .{ .seed = 1, .write_short = .always };
    var opened = testOpenTerminal(.{ .output = &output }, options);
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    // A short write takes the first bytes, at least one.
    const size = try testWrite(io, fd, "abc");
    try testing.expect(size >= 1);
    try testing.expect(size < 3);
    try testing.expectEqualStrings("abc"[0..@intCast(size)], output.buffered());
}

test "IO.queueWrite when the terminal write fails" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    const options: Options = .{ .seed = 1, .write_fail = .always };
    var opened = testOpenTerminal(.{ .output = &output }, options);
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    try testing.expectEqual(result_interrupted, try testWrite(io, fd, "abc"));
    try testing.expectEqualStrings("", output.buffered());
}

test "IO.queueWrite when the terminal hangs up" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    var opened = testOpenTerminal(.{ .output = &output }, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    io.terminal.?.is_hung_up = true;
    try testing.expectEqual(result_io_error, try testWrite(io, fd, "abc"));
    try testing.expectEqualStrings("", output.buffered());
}

test "IO.queueWrite when the terminal write is slow" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    const options: Options = .{ .seed = 1, .terminal_write_slow = .always };
    var opened = testOpenTerminal(.{ .output = &output }, options);
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    const start_ms = io.readClockMs();
    io.queueWrite(.{ .operation = .frame_write }, fd, "abc");
    io.submit();
    try testing.expectEqual(null, io.take());
    try testing.expectEqualStrings("", output.buffered());
    // Two waits reach any time up to 2 ticks.
    io.submitAndWait(constants.tick_ms);
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(3, io.take().?.result);
    try testing.expectEqualStrings("abc", output.buffered());
    try testing.expect(io.readClockMs() >= start_ms + 1);
    try testing.expect(io.readClockMs() <= start_ms + 2 * constants.tick_ms);
}

test "IO.queueWrite when only terminal writes are slow" {
    var io = IO.init(&.{}, .{ .seed = 1, .terminal_write_slow = .always });
    defer io.deinit();
    var buffer: [8]u8 = undefined;
    var stdout: std.Io.Writer = .fixed(&buffer);
    io.stdout = &stdout;

    try testing.expectEqual(3, try testWrite(&io, std.posix.STDOUT_FILENO, "{}\n"));
    try testing.expectEqualStrings("{}\n", stdout.buffered());
}

test "IO.queueWrite when the terminal hangs up during a slow write" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    const options: Options = .{ .seed = 1, .terminal_write_slow = .always };
    var opened = testOpenTerminal(.{ .output = &output }, options);
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    io.queueWrite(.{ .operation = .frame_write }, fd, "abc");
    io.submit();
    try testing.expectEqual(null, io.take());
    // The hang up ends the waiting write before its time.
    io.terminal.?.is_hung_up = true;
    io.submit();
    try testing.expectEqual(result_io_error, io.take().?.result);
    try testing.expectEqualStrings("", output.buffered());
}

test "IO.queueWrite when the terminal write ends without a byte" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    const options: Options = .{ .seed = 1, .terminal_again = .always };
    var opened = testOpenTerminal(.{ .output = &output }, options);
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    try testing.expectEqual(result_again, try testWrite(io, fd, "abc"));
    try testing.expectEqualStrings("", output.buffered());
}

test "IO.cancelSync when the terminal has two reads and a write" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    var opened = testOpenTerminal(.{ .output = &output }, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    var read_buffers: [2][4]u8 = undefined;
    for (&read_buffers, 0..) |*read_buffer, slot| {
        io.queueRead(.{ .operation = .file_read, .slot = @intCast(slot) }, fd, read_buffer);
    }
    io.queueWrite(.{ .operation = .frame_write }, fd, "abc");
    io.submit();
    io.cancelSync(fd);
    // The write was done at the submit, so it keeps its result.
    try testing.expectEqual(3, io.take().?.result);
    for (0..read_buffers.len) |slot| {
        const completion = io.take().?;
        try testing.expectEqual(slot, completion.user_data.slot);
        try testing.expectEqual(result_canceled, completion.result);
    }
    try testing.expectEqual(null, io.take());
}

test "IO.cancelSync when a slow terminal write waits" {
    var buffer: [8]u8 = undefined;
    var output: std.Io.Writer = .fixed(&buffer);
    const options: Options = .{ .seed = 1, .terminal_write_slow = .always };
    var opened = testOpenTerminal(.{ .output = &output }, options);
    const io = &opened.io;
    const fd = opened.fd;
    defer testClose(io, fd);

    io.queueWrite(.{ .operation = .frame_write }, fd, "abc");
    io.submit();
    io.cancelSync(fd);
    try testing.expectEqual(result_canceled, io.take().?.result);
    try testing.expectEqualStrings("", output.buffered());
}

test "IO.cancelSync when a file read holds the terminal's number" {
    var io, const file_fd = testOpen(&test_files, .{ .seed = 1, .read_slow = .always });
    defer io.deinit();
    io.terminal = .{};
    var buffers: [2][4]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, file_fd, &buffers[0]);
    io.submit();
    io.close(file_fd);
    const fd = io.openTerminal().?;
    defer io.close(fd);
    try testing.expectEqual(file_fd, fd);

    // Only the terminal's read ends, as the file read keeps its old file.
    io.queueRead(.{ .operation = .file_read, .slot = 1 }, fd, &buffers[1]);
    io.submit();
    io.cancelSync(fd);
    const completion = io.take().?;
    try testing.expectEqual(1, completion.user_data.slot);
    try testing.expectEqual(result_canceled, completion.result);
    try testing.expectEqual(1, io.running_count);
}

test "IO.close when a terminal read is done" {
    var opened = testOpenTerminal(.{ .input = "q" }, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    defer io.deinit();

    // A done read whose completion is not taken lets the terminal close.
    var buffer: [4]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    io.close(fd);
    try testing.expectEqual(1, io.take().?.result);
}

test "IO.deinit when a terminal read runs" {
    var opened = testOpenTerminal(.{}, .{ .seed = 1 });
    const io = &opened.io;
    const fd = opened.fd;
    var buffer: [4]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    try testing.expectEqual(1, io.running_count);
    io.deinit();
}
