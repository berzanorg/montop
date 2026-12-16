//! This file holds every syscall and `cpuid` instruction the program runs.
//! Each tick's reads and socket operations go through one io_uring ring.
//! Plain syscalls run only at startup and on rare events.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const linux = std.os.linux;
const constants = @import("constants.zig");
const submission_entry_count = constants.submission_entry_count;
const completion_entry_count = constants.completion_entry_count;
const Operation = @import("io.zig").Operation;
const Address = @import("io.zig").Address;
const UserData = @import("io.zig").UserData;
const Completion = @import("io.zig").Completion;
const CpuidRegisters = @import("io.zig").CpuidRegisters;
const DeviceNumber = @import("io.zig").DeviceNumber;
const Dimensions = @import("io.zig").Dimensions;
const stdx = @import("stdx.zig");

/// With `O_NONBLOCK`, a write to a full terminal fails instead of waiting.
/// It also lets a ring read or write wait by `poll`, not on a kernel worker (`io_uring/rw.c`).
const terminal_flags: linux.O = .{
    .ACCMODE = .RDWR,
    .NOCTTY = true,
    .NONBLOCK = true,
    .CLOEXEC = true,
};

/// This says why the ring could not be made.
pub const InitError = error{
    /// This means the kernel has no io_uring or lacks a needed feature.
    NotSupported,
    /// This means the sysctl `kernel.io_uring_disabled` or a seccomp policy forbids io_uring.
    PermissionDenied,
    /// This means the kernel had no memory or no file descriptor left.
    SystemResources,
};

/// Each queued buffer or address must stay unchanged until its completion is taken.
pub const IO = struct {
    ring: linux.IoUring,
    /// This counts operations written but not yet taken by the kernel.
    queued_count: u32,
    /// This counts operations the kernel took whose completion is not read yet.
    in_flight_count: u32,

    pub fn init() InitError!IO {
        var ring = linux.IoUring.init(
            submission_entry_count,
            linux.IORING_SETUP_SUBMIT_ALL,
        ) catch |err| return switch (err) {
            // A kernel lacking io_uring (`ENOSYS`) or `SUBMIT_ALL` (`EINVAL`) is not supported.
            // An errno std does not know counts the same.
            error.SystemOutdated, error.ArgumentsInvalid, error.Unexpected => error.NotSupported,
            error.PermissionDenied => error.PermissionDenied,
            error.SystemResources,
            error.ProcessFdQuotaExceeded,
            error.SystemFdQuotaExceeded,
            error.OutOfMemory,
            error.LockedMemoryLimitExceeded,
            // A security module can deny the mapping (`security_mmap_file` in `mm/util.c`).
            error.AccessDenied,
            => error.SystemResources,
            // These are bugs, as this file and std choose the entry count, parameters and mapping.
            error.EntriesZero,
            error.EntriesNotPowerOfTwo,
            error.ParamsOutsideAccessibleAddressSpace,
            error.MemoryMappingNotSupported,
            error.MappingAlreadyExists,
            => unreachable,
        };
        errdefer ring.deinit();
        // Linux 6.8 has the wait's `EXT_ARG` and the full queue's `NODROP` (`io_uring/io_uring.c`).
        // With `NODROP` a completion that finds the queue full waits in kernel memory.
        // The queue holds 512 and never fills, since at most 256 operations exist.
        const features = linux.IORING_FEAT_EXT_ARG | linux.IORING_FEAT_NODROP;
        if (ring.features & features != features) return error.NotSupported;
        assert(ring.sq.sqes.len == submission_entry_count);
        assert(ring.cq.cqes.len == completion_entry_count);
        return .{ .ring = ring, .queued_count = 0, .in_flight_count = 0 };
    }

    /// Only the tests call this, as the program exits without it.
    pub fn deinit(io: *IO) void {
        io.ring.deinit();
    }

    /// This queues a read from offset 0, so a `/proc` file starts over (`fs/seq_file.c`).
    pub fn queueRead(io: *IO, user_data: UserData, fd: i32, buffer: []u8) void {
        assert(buffer.len > 0);
        assert(buffer.len <= std.math.maxInt(u32));
        const entry = io.enqueue(user_data, fd);
        entry.prep_read(fd, buffer, 0);
        // A prep clears `user_data`, so it is set after.
        entry.user_data = @bitCast(user_data);
    }

    /// This queues a connect of a socket from `openSocket`.
    pub fn queueConnect(io: *IO, user_data: UserData, fd: i32, address: *const Address) void {
        assert(address.family == linux.AF.INET);
        assert(std.mem.bigToNative(u32, address.addr) >> 24 == 127);
        const entry = io.enqueue(user_data, fd);
        // The kernel reads `sockaddr_in` through the `sockaddr` pointer (`man 2 connect`).
        entry.prep_connect(fd, @ptrCast(address), @sizeOf(Address));
        entry.user_data = @bitCast(user_data);
    }

    /// This queues a send on a connected socket.
    /// io_uring sends with `MSG_NOSIGNAL` (`io_uring/net.c`).
    /// A broken connection gives `EPIPE` without `SIGPIPE`.
    pub fn queueSend(io: *IO, user_data: UserData, fd: i32, buffer: []const u8) void {
        assert(buffer.len > 0);
        assert(buffer.len <= std.math.maxInt(i32));
        const entry = io.enqueue(user_data, fd);
        entry.prep_send(fd, buffer, 0);
        entry.user_data = @bitCast(user_data);
    }

    /// This queues a receive on a connected socket.
    /// It waits by `poll` until bytes or the peer's end come (`io_uring/poll.c`).
    /// A result of 0 means the peer closed.
    pub fn queueReceive(io: *IO, user_data: UserData, fd: i32, buffer: []u8) void {
        assert(buffer.len > 0);
        assert(buffer.len <= std.math.maxInt(u32));
        const entry = io.enqueue(user_data, fd);
        entry.prep_recv(fd, buffer, 0);
        entry.user_data = @bitCast(user_data);
    }

    /// This queues a write at the file's position (`io_uring/rw.c`).
    /// A pipe has no position, so it ignores the offset.
    pub fn queueWrite(io: *IO, user_data: UserData, fd: i32, buffer: []const u8) void {
        assert(buffer.len > 0);
        assert(buffer.len <= std.math.maxInt(i32));
        const offset_position: u64 = @bitCast(@as(i64, -1));
        const entry = io.enqueue(user_data, fd);
        entry.prep_write(fd, buffer, offset_position);
        entry.user_data = @bitCast(user_data);
    }

    /// This makes every waiting operation of `fd` report `-ECANCELED`.
    /// A racing completion can keep its result (`io_poll_cancel` in `io_uring/poll.c`).
    /// Task work posts the canceled poll requests before the call returns (`io_uring/poll.c`).
    /// An operation the kernel has not taken, or one already done, stays as it is.
    /// A request on a kernel worker is not waited for and can complete later (`io_uring/cancel.c`).
    pub fn cancelSync(io: *IO, fd: i32) void {
        assert(fd >= 0);
        const cancel: linux.io_uring_sync_cancel_reg = .{
            .addr = 0,
            .fd = fd,
            .flags = linux.IORING_ASYNC_CANCEL_FD | linux.IORING_ASYNC_CANCEL_ALL,
            // With `ALL` the kernel never waits, so it skips the timeout (`io_uring/cancel.c`).
            .timeout = .{ .sec = 0, .nsec = 0 },
            .pad = @splat(0),
        };
        // The kernel takes exactly one argument here (`io_uring/register.c`).
        const result = linux.io_uring_register(io.ring.fd, .REGISTER_SYNC_CANCEL, &cancel, 1);
        // The result counts the canceled operations (`__io_async_cancel` in `io_uring/cancel.c`).
        // The descriptors are open and the registration fields are valid.
        assert(linux.errno(result) == .SUCCESS);
    }

    /// This takes a submission entry and counts it as queued.
    /// Untaken completions still count against the queue limit.
    fn enqueue(io: *IO, user_data: UserData, fd: i32) *linux.io_uring_sqe {
        assert(user_data.padding == 0);
        assert(fd >= 0);
        // A source is never queued twice, so the submission queue has room.
        assert(io.queued_count + io.in_flight_count < submission_entry_count);
        const entry = io.ring.get_sqe() catch unreachable;
        io.queued_count += 1;
        return entry;
    }

    /// This passes the queued operations to the kernel without waiting.
    /// Entries the kernel did not take stay queued and go with the next call.
    pub fn submit(io: *IO) void {
        if (io.queued_count == 0) return;
        const taken_count = io.ring.submit() catch |err| switch (err) {
            // Each of these means the kernel took nothing (`io_uring/io_uring.c`).
            // Std's `Unexpected` here is `ENOMEM` from the first submit (`io_uring/tctx.c`).
            error.SystemResources,
            error.CompletionQueueOvercommitted,
            error.SignalInterrupt,
            error.Unexpected,
            => 0,
            error.FileDescriptorInvalid,
            error.FileDescriptorInBadState,
            error.SubmissionQueueEntryInvalid,
            error.BufferInvalid,
            error.RingShuttingDown,
            error.OpcodeNotSupported,
            error.InvalidThread,
            => unreachable, // This file makes the ring and its entries, so these are bugs.
        };
        io.countTaken(taken_count);
    }

    /// This passes the queued operations to the kernel and waits for one completion or a timeout.
    /// It returns early on a signal, or when the kernel took only some entries.
    pub fn submitAndWait(io: *IO, timeout_ms: u64) void {
        assert(io.ring.fd >= 0);
        assert(timeout_ms > 0);
        assert(timeout_ms <= constants.tick_ms);
        const submit_count = io.ring.flush_sq();
        assert(submit_count == io.queued_count);

        // The timeout counts from now on `CLOCK_MONOTONIC` (`io_uring/io_uring.c`).
        comptime assert(constants.tick_ms < std.time.ms_per_s);
        const timeout: linux.kernel_timespec = .{
            .sec = 0,
            .nsec = @intCast(timeout_ms * std.time.ns_per_ms),
        };
        var argument: linux.io_uring_getevents_arg = .{
            .sigmask = 0,
            .sigmask_sz = 0,
            .pad = 0,
            .ts = @intFromPtr(&timeout),
        };
        // Std's `enter` always sends a signal mask, so it cannot pass a timeout (`os/linux.zig`).
        const result = linux.syscall6(
            .io_uring_enter,
            @as(u32, @bitCast(io.ring.fd)),
            submit_count,
            1,
            linux.IORING_ENTER_GETEVENTS | linux.IORING_ENTER_EXT_ARG,
            @intFromPtr(&argument),
            @sizeOf(linux.io_uring_getevents_arg),
        );
        switch (linux.errno(result)) {
            .SUCCESS => {},
            // Each of these means the kernel took nothing (`io_uring/io_uring.c`).
            .AGAIN, .NOMEM, .BUSY, .INTR, .TIME => return,
            // This file makes the ring and the argument, so any other errno is a bug.
            else => unreachable,
        }
        // This counts what the kernel took, even when a timeout or signal came after.
        assert(result <= submit_count);
        io.countTaken(@intCast(result));
    }

    /// This moves the operations the kernel took from queued to in flight.
    fn countTaken(io: *IO, taken_count: u32) void {
        assert(taken_count <= io.queued_count);
        io.queued_count -= taken_count;
        io.in_flight_count += taken_count;
        assert(io.queued_count == io.ring.sq_ready());
    }

    /// This takes one ready completion without calling the kernel, or returns `null`.
    pub fn take(io: *IO) ?Completion {
        if (io.ring.cq_ready() == 0) return null;
        assert(io.in_flight_count > 0);
        const entry = io.ring.cq.cqes[io.ring.cq.head.* & io.ring.cq.mask];
        io.ring.cq_advance(1);
        io.in_flight_count -= 1;

        // The kernel returns `user_data` unchanged, so a bad value means memory is broken.
        // Safety checks make `@fromBackingInt` crash on a byte that is not a tag.
        // The low byte is `operation`, since a packed struct starts at its lowest bits.
        _ = @as(Operation, @fromBackingInt(@as(u8, @truncate(entry.user_data))));
        const user_data: UserData = @bitCast(entry.user_data);
        assert(user_data.padding == 0);
        return .{ .user_data = user_data, .result = entry.res };
    }

    /// This opens a file to read, or returns `null` when it cannot.
    /// The flag `O_NONBLOCK` keeps ring reads off kernel worker threads in normal running.
    /// A ring read that would block waits by `poll`, if the file has it (`io_uring/poll.c`).
    pub fn open(io: *IO, path: [:0]const u8) ?i32 {
        _ = io;
        assert(path.len > 0);
        const flags: linux.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true };
        const result = linux.open(path, flags, 0);
        switch (linux.errno(result)) {
            .SUCCESS => {},
            // The program gives the path and no `dirfd`, so `EFAULT` and `EBADF` are bugs.
            // A file system can give `EINVAL` (`fs/kernfs/file.c`), so that one is `null`.
            .FAULT, .BADF => unreachable,
            else => return null,
        }
        assert(result <= std.math.maxInt(i32));
        return @intCast(result);
    }

    /// This makes a TCP socket for IPv4, or returns `null` when it cannot.
    /// It needs no `SOCK_NONBLOCK`, as a ring operation polls when it must wait (`io_uring/net.c`).
    pub fn openSocket(io: *IO) ?i32 {
        _ = io;
        const result = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        switch (linux.errno(result)) {
            .SUCCESS => {},
            // The family, the type and the flag are valid (`net/socket.c`).
            .INVAL => unreachable,
            // Any other error is a limit, like `EMFILE`, or a security policy, like `EACCES`.
            else => return null,
        }
        assert(result <= std.math.maxInt(i32));
        return @intCast(result);
    }

    /// This closes a file or a socket.
    /// Linux frees the descriptor even when `close` fails (`fs/open.c`).
    pub fn close(io: *IO, fd: i32) void {
        _ = io;
        assert(fd >= 0);
        const result = linux.close(fd);
        assert(linux.errno(result) != .BADF);
    }

    /// This reads a file once from offset 0, or returns `null` when it cannot.
    /// A result equal to the buffer length means the file may be longer.
    pub fn read(io: *IO, fd: i32, buffer: []u8) ?usize {
        _ = io;
        assert(fd >= 0);
        assert(buffer.len > 0);
        const result = linux.pread(fd, buffer.ptr, buffer.len, 0);
        switch (linux.errno(result)) {
            .SUCCESS => {},
            // The buffer and the file come from the program, so these are bugs.
            // A sysfs file can give `EINVAL` from its read (`fs/kernfs/file.c`), so that is `null`.
            .FAULT, .BADF, .SPIPE => unreachable,
            else => return null,
        }
        assert(result <= buffer.len);
        return result;
    }

    /// This watches `path` for `IN_CREATE`, or returns `null` on failure.
    /// With `IN_NONBLOCK`, a ring read of an empty queue waits by `poll` (`io_uring/poll.c`).
    /// A read gives whole events only (`inotify_read` in `fs/notify/inotify/inotify_user.c`).
    pub fn openInotify(io: *IO, path: [:0]const u8) ?i32 {
        assert(path.len > 0);
        const result = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        switch (linux.errno(result)) {
            .SUCCESS => {},
            // Both flags are valid (`fs/notify/inotify/inotify_user.c`).
            .INVAL => unreachable,
            else => return null,
        }
        assert(result <= std.math.maxInt(i32));
        const fd: i32 = @intCast(result);
        const watch_result = linux.inotify_add_watch(fd, path, linux.IN.CREATE);
        switch (linux.errno(watch_result)) {
            .SUCCESS => return fd,
            // The path pointer and the instance are both valid.
            .FAULT, .BADF => unreachable,
            // Watch setup can fail the security check
            // (`inotify_find_inode` in `fs/notify/inotify/inotify_user.c`).
            else => {
                io.close(fd);
                return null;
            },
        }
    }

    /// This opens a signalfd for the signals and then blocks them, or returns `null` on failure.
    /// A blocked signal waits for a read instead of running its action (`man 2 signalfd`).
    /// With `SFD_NONBLOCK`, a ring read waits by `poll`, not on a kernel worker (`io_uring/rw.c`).
    /// A read gives whole records (`signalfd_read` in `fs/signalfd.c`).
    pub fn openSignalfd(io: *IO, signals: linux.sigset_t) ?i32 {
        _ = io;
        assert(!std.meta.eql(signals, linux.sigemptyset()));
        // Linux drops these two from the set without an error (`do_signalfd4` in `fs/signalfd.c`).
        assert(!linux.sigismember(&signals, .KILL));
        assert(!linux.sigismember(&signals, .STOP));
        const result = linux.signalfd(-1, &signals, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC);
        switch (linux.errno(result)) {
            .SUCCESS => {},
            // The size, the flags and the pointer are valid (`fs/signalfd.c`).
            .INVAL, .FAULT => unreachable,
            // Any other error is a limit, like `EMFILE` or `ENOMEM`.
            else => return null,
        }
        assert(result <= std.math.maxInt(i32));
        // The size, the operation and the pointer are valid (`kernel/signal.c`).
        const block_result = linux.sigprocmask(linux.SIG.BLOCK, &signals, null);
        assert(linux.errno(block_result) == .SUCCESS);
        return @intCast(result);
    }

    /// This returns the number of a block device, or `null` when the path is not one.
    /// It follows a symbolic link (`vfs_statx` in `fs/stat.c`).
    /// It needs no access to the device itself (`vfs_getattr` in `fs/stat.c`).
    pub fn readDeviceNumber(io: *IO, path: [:0]const u8) ?DeviceNumber {
        _ = io;
        assert(path.len > 0);
        var statx: linux.Statx = undefined;
        const result = linux.statx(linux.AT.FDCWD, path, 0, .{ .TYPE = true }, &statx);
        switch (linux.errno(result)) {
            .SUCCESS => {},
            // The program gives the path and `AT_FDCWD`, so `EFAULT` and `EBADF` are bugs.
            .FAULT, .BADF => unreachable,
            else => return null,
        }
        // Linux always fills the mode and the device number (`generic_fillattr` in `fs/stat.c`).
        if (!linux.S.ISBLK(statx.mode)) return null;
        return .{ .major = statx.rdev_major, .minor = statx.rdev_minor };
    }

    /// This runs the `cpuid` instruction for one leaf, with subleaf 0.
    /// It gives 0 in every register on a CPU that is not x86_64.
    pub fn readCpuid(io: *IO, leaf: u32) CpuidRegisters {
        _ = io;
        // This return keeps the x86_64 assembly out of other builds.
        if (builtin.cpu.arch != .x86_64) return .{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 };
        var eax: u32 = undefined;
        var ebx: u32 = undefined;
        var ecx: u32 = undefined;
        var edx: u32 = undefined;
        // This is the assembly of the private `cpuid` in Zig's `std/zig/system/x86.zig`.
        asm volatile ("cpuid"
            : [_] "={eax}" (eax),
              [_] "={ebx}" (ebx),
              [_] "={ecx}" (ecx),
              [_] "={edx}" (edx),
            : [_] "{eax}" (leaf),
              [_] "{ecx}" (@as(u32, 0)),
        );
        return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
    }

    /// This returns the time on `CLOCK_MONOTONIC` in whole ms, rounded down.
    /// Rounding down means a wait to a deadline never ends early.
    pub fn readClockMs(io: *IO) u64 {
        _ = io;
        var time: linux.timespec = undefined;
        // Linux always has `CLOCK_MONOTONIC` (`kernel/time/posix-timers.c`).
        const result = linux.clock_gettime(.MONOTONIC, &time);
        assert(linux.errno(result) == .SUCCESS);
        assert(time.sec >= 0);
        assert(time.nsec >= 0);
        assert(time.nsec < std.time.ns_per_s);
        const seconds: u64 = @intCast(time.sec);
        const nanoseconds: u64 = @intCast(time.nsec);
        return seconds * std.time.ms_per_s + nanoseconds / std.time.ns_per_ms;
    }

    /// This opens the controlling terminal, or returns `null` when the process has none
    /// (`tty_open_current_tty` in `drivers/tty/tty_io.c`).
    pub fn openTerminal(io: *IO) ?i32 {
        _ = io;
        const result = linux.open("/dev/tty", terminal_flags, 0);
        switch (linux.errno(result)) {
            .SUCCESS => {},
            // The program gives the path and no `dirfd`, so `EFAULT` and `EBADF` are bugs.
            .FAULT, .BADF => unreachable,
            else => return null,
        }
        assert(result <= std.math.maxInt(i32));
        return @intCast(result);
    }

    /// This reads the size of a terminal, or returns `null` when the call fails.
    pub fn readDimensions(io: *IO, fd: i32) ?Dimensions {
        _ = io;
        assert(fd >= 0);
        var winsize: std.posix.winsize = undefined;
        const result = linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&winsize));
        if (!isIoctlSuccessful(result)) return null;
        return .{ .row_count = winsize.row, .column_count = winsize.col };
    }

    /// This says if this process is in the foreground, or `null` when it cannot tell.
    pub fn readForeground(io: *IO, fd: i32) ?bool {
        _ = io;
        assert(fd >= 0);
        var foreground_group: linux.pid_t = undefined;
        if (!isIoctlSuccessful(linux.tcgetpgrp(fd, &foreground_group))) return null;
        assert(foreground_group >= 0);
        // A process can always read its own group (`getpgid` in `kernel/sys.c`).
        const result = linux.getpgid(0);
        assert(linux.errno(result) == .SUCCESS);
        assert(result <= std.math.maxInt(linux.pid_t));
        const group: linux.pid_t = @intCast(result);
        // A process group outside our PID namespace reads as 0 (`pid_nr_ns` in `kernel/pid.c`).
        if (group == 0) return null;
        return foreground_group == group;
    }

    /// This reads the settings of a terminal, or returns `null` when the call fails.
    pub fn readTermios(io: *IO, fd: i32) ?linux.termios {
        _ = io;
        assert(fd >= 0);
        // The kernel fills only the start of the struct (`include/uapi/asm-generic/termbits.h`).
        var termios = std.mem.zeroes(linux.termios);
        if (!isIoctlSuccessful(linux.tcgetattr(fd, &termios))) return null;
        return termios;
    }

    /// This applies the new settings right away, if it can.
    pub fn writeTermios(io: *IO, fd: i32, termios: linux.termios) void {
        _ = io;
        assert(fd >= 0);
        _ = isIoctlSuccessful(linux.tcsetattr(fd, .NOW, &termios));
    }

    /// This throws away output the terminal has not shown yet, if it can.
    pub fn discardTerminalOutput(io: *IO, fd: i32) void {
        _ = io;
        assert(fd >= 0);
        // Zig's std lacks this Linux constant (`include/uapi/asm-generic/termbits-common.h`).
        const TCOFLUSH = 1;
        // Linux drops the output in `__tty_perform_flush` (`drivers/tty/tty_ioctl.c`).
        _ = isIoctlSuccessful(linux.ioctl(fd, linux.T.CFLSH, TCOFLUSH));
    }

    /// This writes to a terminal once, or returns `null` when the write fails.
    /// A write can take only the first bytes.
    pub fn writeTerminal(io: *IO, fd: i32, buffer: []const u8) ?usize {
        _ = io;
        assert(fd >= 0);
        assert(buffer.len > 0);
        const result = linux.write(fd, buffer.ptr, buffer.len);
        switch (linux.errno(result)) {
            .SUCCESS => {},
            // The buffer and the file come from the program, so these are bugs.
            .FAULT, .BADF => unreachable,
            // A full terminal gives `EAGAIN` (`n_tty_write` in `drivers/tty/n_tty.c`).
            // A hung up terminal gives `EIO` (`hung_up_tty_write` in `drivers/tty/tty_io.c`).
            else => return null,
        }
        assert(result <= buffer.len);
        return result;
    }
};

/// This says if a terminal `ioctl` worked, which a hang up or the background can stop.
/// A hung up terminal gives `EIO` (`hung_up_tty_ioctl` in `drivers/tty/tty_io.c`).
fn isIoctlSuccessful(result: usize) bool {
    return switch (linux.errno(result)) {
        .SUCCESS => true,
        // The buffer and the file come from the program, so these are bugs.
        .FAULT, .BADF => unreachable,
        else => false,
    };
}

const testing = std.testing;

/// This makes a ring, or skips the test where io_uring is not allowed.
fn testInit() !IO {
    comptime assert(builtin.os.tag == .linux);
    return IO.init() catch |err| switch (err) {
        error.NotSupported, error.PermissionDenied => error.SkipZigTest,
        error.SystemResources => err,
    };
}

/// This fails when the process has a second thread, like an io_uring worker `iou-wrk-*`.
/// Workers are threads of the process (`create_io_thread` in `kernel/fork.c`).
/// An idle worker lives 5 s (`io_uring/io-wq.c`), so a check right after a step sees it.
fn expectNoWorker(io: *IO) !void {
    // This holds `/proc/self/status`, even with long CPU and node masks.
    var buffer: [16 * 1024]u8 = undefined;
    const fd = io.open("/proc/self/status").?;
    defer io.close(fd);
    const size = io.read(fd, &buffer).?;
    try testing.expect(size < buffer.len);
    try testing.expect(std.mem.find(u8, buffer[0..size], "\nThreads:\t1\n") != null);
}

/// This waits up to ten ticks for a late completion.
fn testTake(io: *IO) !Completion {
    for (0..10) |_| {
        io.submitAndWait(constants.tick_ms);
        if (io.take()) |completion| return completion;
    }
    return error.TestUnexpectedResult;
}

/// This makes a pipe whose read end does not block.
fn openPipe() ![2]i32 {
    var fds: [2]i32 = undefined;
    const result = linux.pipe2(&fds, .{ .NONBLOCK = true, .CLOEXEC = true });
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    return fds;
}

/// This writes all the bytes to a pipe, a socket or a pseudoterminal.
fn writeBytes(fd: i32, bytes: []const u8) !void {
    const result = linux.write(fd, bytes.ptr, bytes.len);
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    try testing.expectEqual(bytes.len, result);
}

/// This makes a socket bound to a free port of `127.0.0.1`, and returns it with its address.
fn openBoundSocket(io: *IO) !struct { i32, Address } {
    const fd = io.openSocket().?;
    errdefer io.close(fd);
    // The free port the kernel picks for port 0 is read by `getsockname`.
    var address: Address = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    const bind_result = linux.bind(fd, @ptrCast(&address), @sizeOf(Address));
    try testing.expectEqual(.SUCCESS, linux.errno(bind_result));
    var size: linux.socklen_t = @sizeOf(Address);
    const name_result = linux.getsockname(fd, @ptrCast(&address), &size);
    try testing.expectEqual(.SUCCESS, linux.errno(name_result));
    try testing.expectEqual(@sizeOf(Address), size);
    return .{ fd, address };
}

/// This makes a listening socket on a free port of `127.0.0.1`, and returns it with its address.
fn openListeningSocket(io: *IO, backlog: u32) !struct { i32, Address } {
    const fd, const address = try openBoundSocket(io);
    errdefer io.close(fd);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.listen(fd, backlog)));
    return .{ fd, address };
}

/// This connects a new socket through the ring.
fn testConnect(io: *IO, address: *const Address) !i32 {
    const fd = io.openSocket().?;
    errdefer io.close(fd);
    io.queueConnect(.{ .operation = .socket }, fd, address);
    const completion = try testTake(io);
    try testing.expectEqual(UserData{ .operation = .socket }, completion.user_data);
    try testing.expectEqual(0, completion.result);
    return fd;
}

/// This takes a connection that the listener holds.
fn acceptSocket(listener: i32) !i32 {
    const result = linux.accept4(listener, null, null, linux.SOCK.CLOEXEC);
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    assert(result <= std.math.maxInt(i32));
    return @intCast(result);
}

/// This closes a socket with a reset (`tcp_close` in `net/ipv4/tcp.c`).
fn closeWithReset(io: *IO, fd: i32) !void {
    const linger: linux.linger = .{ .onoff = 1, .linger = 0 };
    const result = linux.setsockopt(
        fd,
        linux.SOL.SOCKET,
        linux.SO.LINGER,
        std.mem.asBytes(&linger),
        @sizeOf(linux.linger),
    );
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    io.close(fd);
}

/// This is the result of an operation that failed with `errno`.
fn buildResultFailed(errno: linux.E) i32 {
    return -@as(i32, @backingInt(errno));
}

test "IO.queueRead" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const fd = io.open("/proc/stat").?;
    defer io.close(fd);

    for (0..2) |_| {
        var buffer: [32 * 1024]u8 = undefined;
        io.queueRead(.{ .operation = .file_read }, fd, &buffer);
        io.submit();
        // A `/proc` read does not wait for data, so the submit ends it (`io_uring/rw.c`).
        const completion = io.take().?;
        try expectNoWorker(&io);
        try testing.expect(completion.result > 0);
        const size: usize = @intCast(completion.result);
        // Offset 0 starts the file over (`fs/seq_file.c`), so the second read starts at the top.
        try testing.expect(std.mem.startsWith(u8, buffer[0..size], "cpu "));
    }
    try testing.expectEqual(0, io.queued_count);
    try testing.expectEqual(0, io.in_flight_count);
}

test "IO.queueRead when the queue is full" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const fd = io.open("/proc/loadavg").?;
    defer io.close(fd);

    // This is the most `queueRead` allows.
    const read_count = submission_entry_count;
    var buffers: [read_count][1]u8 = undefined;
    for (&buffers) |*buffer| io.queueRead(.{ .operation = .file_read }, fd, buffer);
    try testing.expectEqual(read_count, io.queued_count);
    io.submit();
    try expectNoWorker(&io);
    try testing.expectEqual(0, io.queued_count);
    try testing.expectEqual(read_count, io.in_flight_count);

    var completion_count: u32 = 0;
    while (io.take()) |completion| : (completion_count += 1) {
        assert(completion_count < read_count);
        try testing.expectEqual(1, completion.result);
    }
    try testing.expectEqual(read_count, completion_count);
    for (buffers) |buffer| try testing.expect(std.ascii.isDigit(buffer[0]));
    try testing.expectEqual(0, io.in_flight_count);
}

test "IO.queueConnect" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const listener, const address = try openListeningSocket(&io, 1);
    defer io.close(listener);

    const fd = try testConnect(&io, &address);
    defer io.close(fd);
    try expectNoWorker(&io);
    try testing.expectEqual(0, io.queued_count);
    try testing.expectEqual(0, io.in_flight_count);
}

test "IO.queueConnect when nothing listens" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    // The bound socket reserves the port without listening.
    const bound, const address = try openBoundSocket(&io);
    defer io.close(bound);

    const fd = io.openSocket().?;
    defer io.close(fd);
    io.queueConnect(.{ .operation = .socket }, fd, &address);
    const completion = try testTake(&io);
    try expectNoWorker(&io);
    try testing.expectEqual(buildResultFailed(.CONNREFUSED), completion.result);
    try testing.expectEqual(0, io.in_flight_count);
}

test "IO.queueSend" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const listener, const address = try openListeningSocket(&io, 1);
    defer io.close(listener);
    const fd = try testConnect(&io, &address);
    defer io.close(fd);
    const server = try acceptSocket(listener);
    defer io.close(server);

    const request = "GET /metrics HTTP/1.1\r\n\r\n";
    io.queueSend(.{ .operation = .socket }, fd, request);
    const completion = try testTake(&io);
    try expectNoWorker(&io);
    try testing.expectEqual(UserData{ .operation = .socket }, completion.user_data);
    try testing.expectEqual(@as(i32, request.len), completion.result);
    var buffer: [64]u8 = undefined;
    const result = linux.read(server, &buffer, buffer.len);
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    try testing.expectEqualStrings(request, buffer[0..result]);
}

test "IO.queueSend when the peer ends" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // A send after a close still goes.
    // The peer answers it with a reset (`net/ipv4/tcp_minisocks.c`).
    // A receive then gives 0 (`tcp_recvmsg_locked` in `net/ipv4/tcp.c`).
    // After a close, the receive finds the close first.
    // After a reset, the send already took the error.
    const cases = [_]struct { reset: bool, send_result: i32 }{
        .{ .reset = false, .send_result = 3 },
        .{ .reset = true, .send_result = buildResultFailed(.CONNRESET) },
    };
    for (cases) |case| {
        var io = try testInit();
        defer io.deinit();
        const listener, const address = try openListeningSocket(&io, 1);
        defer io.close(listener);
        const fd = try testConnect(&io, &address);
        defer io.close(fd);
        const server = try acceptSocket(listener);
        if (case.reset) try closeWithReset(&io, server) else io.close(server);

        io.queueSend(.{ .operation = .socket }, fd, "GET");
        try testing.expectEqual(case.send_result, (try testTake(&io)).result);
        var buffer: [8]u8 = undefined;
        io.queueReceive(.{ .operation = .socket }, fd, &buffer);
        try testing.expectEqual(0, (try testTake(&io)).result);
        try expectNoWorker(&io);
    }
}

test "IO.queueReceive" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const listener, const address = try openListeningSocket(&io, 1);
    defer io.close(listener);
    const fd = try testConnect(&io, &address);
    defer io.close(fd);
    const server = try acceptSocket(listener);
    defer io.close(server);

    var buffer: [4]u8 = undefined;
    io.queueReceive(.{ .operation = .socket }, fd, &buffer);
    io.submit();
    try testing.expectEqual(null, io.take());
    try expectNoWorker(&io);
    try writeBytes(server, "abcde");
    const first = try testTake(&io);
    try testing.expectEqual(UserData{ .operation = .socket }, first.user_data);
    try testing.expectEqual(4, first.result);
    try testing.expectEqualStrings("abcd", &buffer);
    // The last byte waits in the socket, so the next receive is done at the submit.
    io.queueReceive(.{ .operation = .socket }, fd, &buffer);
    io.submit();
    try testing.expectEqual(1, io.take().?.result);
    try testing.expectEqual('e', buffer[0]);
    try expectNoWorker(&io);
    try testing.expectEqual(0, io.in_flight_count);
}

test "IO.queueReceive when the peer ends" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const cases = [_]struct { reset: bool, result: i32 }{
        .{ .reset = false, .result = 0 },
        .{ .reset = true, .result = buildResultFailed(.CONNRESET) },
    };
    for (cases) |case| {
        var io = try testInit();
        defer io.deinit();
        const listener, const address = try openListeningSocket(&io, 1);
        defer io.close(listener);
        const fd = try testConnect(&io, &address);
        defer io.close(fd);
        const server = try acceptSocket(listener);

        var buffer: [8]u8 = undefined;
        {
            errdefer io.close(server);
            io.queueReceive(.{ .operation = .socket }, fd, &buffer);
            io.submit();
            try testing.expectEqual(null, io.take());
        }
        if (case.reset) try closeWithReset(&io, server) else io.close(server);
        try testing.expectEqual(case.result, (try testTake(&io)).result);
        try expectNoWorker(&io);
    }
}

test "IO.queueWrite" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    // This pipe blocks, like the standard output a shell makes.
    var fds: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    defer io.close(fds[0]);
    defer io.close(fds[1]);

    const user_data: UserData = .{ .operation = .line_write };
    io.queueWrite(user_data, fds[1], "{}\n");
    io.submit();
    // A pipe with room takes the bytes at the submit.
    try testing.expectEqual(Completion{ .user_data = user_data, .result = 3 }, io.take().?);
    try expectNoWorker(&io);
    var buffer: [8]u8 = undefined;
    const result = linux.read(fds[0], &buffer, buffer.len);
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    try testing.expectEqualStrings("{}\n", buffer[0..result]);
}

test "IO.queueWrite when the pipe is almost full" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    var fds: [2]i32 = undefined;
    try testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    defer io.close(fds[0]);
    defer io.close(fds[1]);
    const pipe_size = linux.fcntl(fds[1], linux.F.GETPIPE_SZ, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(pipe_size));
    const page_size = std.heap.pageSize();
    const pages: [2 * std.heap.page_size_max]u8 = @splat('a');
    // A whole page never merges into another, so each write takes a slot and one stays free.
    for (0..pipe_size / page_size - 1) |_| try writeBytes(fds[1], pages[0..page_size]);

    // The write fills the free slot and stops (`pipe_write` in `fs/pipe.c`).
    io.queueWrite(.{ .operation = .line_write }, fds[1], pages[0 .. 2 * page_size]);
    io.submit();
    try testing.expectEqual(page_size, @as(usize, @intCast(io.take().?.result)));
    try expectNoWorker(&io);
}

test "IO.cancelSync" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const listener, const address = try openListeningSocket(&io, 1);
    defer io.close(listener);
    const fd = try testConnect(&io, &address);
    defer io.close(fd);
    const server = try acceptSocket(listener);
    defer io.close(server);

    var buffer: [8]u8 = undefined;
    io.queueReceive(.{ .operation = .socket }, fd, &buffer);
    io.submit();
    try testing.expectEqual(null, io.take());
    io.cancelSync(fd);
    // The completion is posted when the call returns.
    const completion = io.take().?;
    try expectNoWorker(&io);
    try testing.expectEqual(UserData{ .operation = .socket }, completion.user_data);
    try testing.expectEqual(buildResultFailed(.CANCELED), completion.result);
    try testing.expectEqual(null, io.take());
    try testing.expectEqual(0, io.in_flight_count);
}

test "IO.cancelSync when the connect waits" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    // With a backlog of 1, two connections fill the accept queue.
    // The queue is full only above the backlog (`sk_acceptq_is_full` in `include/net/sock.h`).
    // Then the listener drops each new connect (`tcp_conn_request` in `net/ipv4/tcp_input.c`).
    const listener, const address = try openListeningSocket(&io, 1);
    defer io.close(listener);
    const fd_first = try testConnect(&io, &address);
    defer io.close(fd_first);
    const fd_second = try testConnect(&io, &address);
    defer io.close(fd_second);

    const fd = io.openSocket().?;
    defer io.close(fd);
    io.queueConnect(.{ .operation = .socket }, fd, &address);
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(null, io.take());
    try expectNoWorker(&io);
    try testing.expectEqual(1, io.in_flight_count);
    io.cancelSync(fd);
    // The completion is posted when the call returns.
    const completion = io.take().?;
    try testing.expectEqual(UserData{ .operation = .socket }, completion.user_data);
    try testing.expectEqual(buildResultFailed(.CANCELED), completion.result);
    try testing.expectEqual(null, io.take());
    try testing.expectEqual(0, io.in_flight_count);
}

test "IO.cancelSync when the kernel has not taken the operation" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const listener, const address = try openListeningSocket(&io, 1);
    defer io.close(listener);

    const fd = io.openSocket().?;
    defer io.close(fd);
    io.queueConnect(.{ .operation = .socket }, fd, &address);
    io.cancelSync(fd);
    try testing.expectEqual(0, (try testTake(&io)).result);
    try expectNoWorker(&io);
}

test "IO.cancelSync when the completion is ready" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const listener, const address = try openListeningSocket(&io, 1);
    defer io.close(listener);

    const fd = io.openSocket().?;
    defer io.close(fd);
    io.queueConnect(.{ .operation = .socket }, fd, &address);
    // The wait ends when the connect is done.
    io.submitAndWait(constants.tick_ms);
    try testing.expectEqual(1, io.ring.cq_ready());
    io.cancelSync(fd);
    try testing.expectEqual(0, io.take().?.result);
    try testing.expectEqual(null, io.take());
    try expectNoWorker(&io);
}

test "IO.submit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const fds = try openPipe();
    defer io.close(fds[0]);
    defer io.close(fds[1]);
    try writeBytes(fds[1], "abc");

    var buffer: [8]u8 = undefined;
    io.queueRead(.{ .operation = .file_read, .slot = 7, .generation = 9 }, fds[0], &buffer);
    try testing.expectEqual(1, io.queued_count);
    io.submit();
    // The data is there, so the read is done when the submit returns.
    const completion = io.take().?;
    try expectNoWorker(&io);
    try testing.expectEqual(
        UserData{ .operation = .file_read, .slot = 7, .generation = 9 },
        completion.user_data,
    );
    try testing.expectEqual(3, completion.result);
    try testing.expectEqualStrings("abc", buffer[0..3]);
    try testing.expectEqual(null, io.take());
    try testing.expectEqual(0, io.queued_count);
    try testing.expectEqual(0, io.in_flight_count);
}

test "IO.submit when nothing is queued" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    io.submit();
    try testing.expectEqual(null, io.take());
    try testing.expectEqual(0, io.queued_count);
    try testing.expectEqual(0, io.in_flight_count);
}

test "IO.submitAndWait" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const result = linux.timerfd_create(.MONOTONIC, .{ .NONBLOCK = true, .CLOEXEC = true });
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    assert(result <= std.math.maxInt(i32));
    const timer: i32 = @intCast(result);
    defer io.close(timer);
    const expiry_ms = 20;
    const expiry: linux.itimerspec = .{
        .it_interval = .{ .sec = 0, .nsec = 0 },
        .it_value = .{ .sec = 0, .nsec = expiry_ms * std.time.ns_per_ms },
    };

    // One of a few tries must show the timer ending the wait early, as a delay can spoil a try.
    const try_count_max = 3;
    var try_count: u32 = 0;
    while (try_count < try_count_max) : (try_count += 1) {
        var buffer: [8]u8 = undefined;
        io.queueRead(.{ .operation = .file_read }, timer, &buffer);
        io.submit();
        // The timer is not armed, so the read waits by `poll`.
        try testing.expectEqual(null, io.take());
        try expectNoWorker(&io);

        const start_ms = io.readClockMs();
        const settime_result = linux.timerfd_settime(timer, .{}, &expiry, null);
        try testing.expectEqual(.SUCCESS, linux.errno(settime_result));
        // A try counts only if the wait starts within 1 ms of arming.
        // The timer is then at least 18 ms away.
        // An 18 ms stall between this clock read and the kernel's queue check would still spoil it.
        // User space cannot read the clock inside the syscall.
        const before_wait_ms = io.readClockMs();
        // This is the longest wait allowed.
        io.submitAndWait(constants.tick_ms);
        const wait_ms = io.readClockMs() - start_ms;
        try expectNoWorker(&io);

        const completion = io.take().?;
        // A timer read gives the expiry count as a `u64` in native byte order (`fs/timerfd.c`).
        try testing.expectEqual(8, completion.result);
        try testing.expectEqual(1, std.mem.readInt(u64, &buffer, builtin.cpu.arch.endian()));
        try testing.expect(wait_ms >= expiry_ms);
        try testing.expectEqual(0, io.queued_count);
        try testing.expectEqual(0, io.in_flight_count);
        if (before_wait_ms - start_ms <= 1 and wait_ms < constants.tick_ms) break;
    } else return error.TestUnexpectedResult;
}

test "IO.submitAndWait when nothing completes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const fds = try openPipe();
    defer io.close(fds[0]);

    var buffer: [8]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fds[0], &buffer);
    try testing.expectEqual(1, io.queued_count);
    const start_ms = io.readClockMs();
    // The shortest wait allowed also submits the read.
    io.submitAndWait(1);
    try testing.expect(io.readClockMs() - start_ms >= 1);
    try expectNoWorker(&io);
    try testing.expectEqual(null, io.take());
    try testing.expectEqual(0, io.queued_count);
    try testing.expectEqual(1, io.in_flight_count);

    // Closing the write end ends the read with 0 bytes.
    io.close(fds[1]);
    io.submitAndWait(constants.tick_ms);
    const completion = io.take().?;
    try testing.expectEqual(0, completion.result);
    try testing.expectEqual(0, io.queued_count);
    try testing.expectEqual(0, io.in_flight_count);
}

test "IO.open" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const fd = io.open("/proc/loadavg").?;
    try testing.expect(fd >= 0);
    io.close(fd);
}

test "IO.open when the path is a folder" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    // This path is a link to a folder, like the k10temp device folder that the sampler opens.
    const fd = io.open("/sys/bus/cpu/devices/cpu0").?;
    try testing.expect(fd >= 0);
    io.close(fd);
}

test "IO.open when the file is missing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    try testing.expectEqual(null, io.open("/proc/montop-missing"));
}

test "IO.openSocket" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const first = io.openSocket().?;
    defer io.close(first);
    const second = io.openSocket().?;
    defer io.close(second);
    try testing.expect(first != second);
}

test "IO.read" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const fd = io.open("/proc/loadavg").?;
    defer io.close(fd);

    var buffer: [128]u8 = undefined;
    const size = io.read(fd, &buffer).?;
    try testing.expect(size < buffer.len);
    try testing.expect(std.mem.endsWith(u8, buffer[0..size], "\n"));
    // The second read starts over at offset 0, so its length follows the changed counts.
    const size_again = io.read(fd, &buffer).?;
    try testing.expect(std.ascii.isDigit(buffer[0]));
    try testing.expect(std.mem.endsWith(u8, buffer[0..size_again], "\n"));
}

test "IO.read when the buffer is full" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const fd = io.open("/proc/loadavg").?;
    defer io.close(fd);

    var buffer: [1]u8 = undefined;
    try testing.expectEqual(1, io.read(fd, &buffer).?);
    try testing.expect(std.ascii.isDigit(buffer[0]));
}

test "IO.read when the file is a folder" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const fd = io.open("/").?;
    defer io.close(fd);

    var buffer: [8]u8 = undefined;
    try testing.expectEqual(null, io.read(fd, &buffer));
}

test "IO.openInotify" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    var folder_buffer: [64]u8 = undefined;
    const format = "/tmp/montop-test-folder-{d}";
    const folder = try std.mem.printSentinel(&folder_buffer, format, .{linux.getpid()}, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mkdir(folder, 0o700)));
    defer _ = linux.rmdir(folder);
    var child_buffer: [96]u8 = undefined;
    const child = try std.mem.printSentinel(&child_buffer, "{s}/unit.service", .{folder}, 0);
    defer _ = linux.rmdir(child);
    const fd = io.openInotify(folder).?;
    defer io.close(fd);

    // A buffer 1 byte short of the event gets `EINVAL` (`fs/notify/inotify/inotify_user.c`).
    const header_size = @sizeOf(linux.inotify_event);
    var buffer: [4096]u8 = undefined;
    io.queueRead(.{ .operation = .inotify_read }, fd, buffer[0 .. header_size + 15]);
    io.submit();
    try testing.expectEqual(0, io.queued_count);
    try testing.expectEqual(1, io.in_flight_count);
    try testing.expectEqual(null, io.take());
    try expectNoWorker(&io);
    try testing.expectEqual(.SUCCESS, linux.errno(linux.mkdir(child, 0o700)));
    const too_small = try testTake(&io);
    try testing.expectEqual(.inotify_read, too_small.user_data.operation);
    try testing.expectEqual(buildResultFailed(.INVAL), too_small.result);

    io.queueRead(.{ .operation = .inotify_read }, fd, buffer[0 .. header_size + 16]);
    const created = try testTake(&io);
    try expectNoWorker(&io);
    // The name `unit.service` and its zero are padded to 16 bytes.
    try testing.expectEqual(header_size + 16, created.result);
    const event = std.mem.bytesToValue(linux.inotify_event, buffer[0..header_size]);
    // Watch 1 is the first (`inotify_add_to_idr` in `fs/notify/inotify/inotify_user.c`).
    try testing.expectEqual(1, event.wd);
    try testing.expectEqual(linux.IN.CREATE | linux.IN.ISDIR, event.mask);
    try testing.expectEqual(16, event.len);
    const name = std.mem.sliceTo(buffer[header_size..][0..16], 0);
    try testing.expectEqualStrings("unit.service", name);

    try testing.expectEqual(.SUCCESS, linux.errno(linux.rmdir(child)));
    io.queueRead(.{ .operation = .inotify_read }, fd, &buffer);
    io.submit();
    try testing.expectEqual(null, io.take());
    // Removing the watched folder gives `IN_IGNORED` (`fs/notify/inotify/inotify_fsnotify.c`).
    try testing.expectEqual(.SUCCESS, linux.errno(linux.rmdir(folder)));
    const ignored = try testTake(&io);
    try expectNoWorker(&io);
    try testing.expectEqual(header_size, ignored.result);
    const event_ignored = std.mem.bytesToValue(linux.inotify_event, buffer[0..header_size]);
    try testing.expectEqual(linux.IN.IGNORED, event_ignored.mask);
    try testing.expectEqual(0, event_ignored.len);
    try testing.expectEqual(0, io.in_flight_count);
}

test "IO.openInotify when the folder is missing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    // A leaked instance would take the probe's descriptor (`fs/file.c`).
    const fd_probe = io.open("/proc/loadavg").?;
    io.close(fd_probe);
    try testing.expectEqual(null, io.openInotify("/proc/montop-missing"));
    const fd = io.open("/proc/loadavg").?;
    defer io.close(fd);
    try testing.expectEqual(fd_probe, fd);
}

/// This is the size of one signalfd record.
const signal_record_size = @sizeOf(linux.signalfd_siginfo);

comptime {
    // Linux checks the same size (`signalfd_copyinfo` in `fs/signalfd.c`).
    assert(signal_record_size == 128);
    // The tests read these two together and expect the lower number first.
    assert(@backingInt(linux.SIG.URG) < @backingInt(linux.SIG.WINCH));
}

/// This returns the set of the signals.
fn buildSignals(signals: []const linux.SIG) linux.sigset_t {
    var set = linux.sigemptyset();
    for (signals) |signal| linux.sigaddset(&set, signal);
    return set;
}

/// This returns the signal mask of the calling thread.
fn readSignalMask() linux.sigset_t {
    var mask: linux.sigset_t = undefined;
    assert(linux.errno(linux.sigprocmask(linux.SIG.BLOCK, null, &mask)) == .SUCCESS);
    return mask;
}

/// This sets the signal mask of the calling thread.
fn writeSignalMask(mask: *const linux.sigset_t) void {
    assert(linux.errno(linux.sigprocmask(linux.SIG.SETMASK, mask, null)) == .SUCCESS);
}

/// This sends a signal to the calling thread.
/// The tests send only signals that Linux ignores by default, so a leak is harmless.
fn sendSignal(signal: linux.SIG) !void {
    assert(signal == .URG or signal == .WINCH);
    const result = linux.tgkill(linux.getpid(), linux.gettid(), signal);
    try testing.expectEqual(.SUCCESS, linux.errno(result));
}

/// This returns the signal of the record at `index` in the buffer.
fn getSignal(buffer: []const u8, index: usize) linux.SIG {
    const record = buffer[index * signal_record_size ..][0..signal_record_size];
    return @fromBackingInt(std.mem.bytesToValue(linux.signalfd_siginfo, record).signo);
}

test "IO.openSignalfd" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const mask = readSignalMask();
    defer writeSignalMask(&mask);
    const fd = io.openSignalfd(buildSignals(&.{.URG})).?;
    defer io.close(fd);

    var buffer: [signal_record_size]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    try testing.expectEqual(1, io.in_flight_count);
    try testing.expectEqual(null, io.take());
    try expectNoWorker(&io);
    try sendSignal(.URG);
    const completion = try testTake(&io);
    try expectNoWorker(&io);
    try testing.expectEqual(signal_record_size, completion.result);
    try testing.expectEqual(.URG, getSignal(&buffer, 0));
}

test "IO.openSignalfd when the signal is sent before the read" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const mask = readSignalMask();
    defer writeSignalMask(&mask);
    const fd = io.openSignalfd(buildSignals(&.{.URG})).?;
    defer io.close(fd);

    try sendSignal(.URG);
    var buffer: [signal_record_size]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    // The signal waits, so the read is done at the submit.
    try testing.expectEqual(signal_record_size, io.take().?.result);
    try expectNoWorker(&io);
    try testing.expectEqual(.URG, getSignal(&buffer, 0));
}

test "IO.openSignalfd when several signals wait" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const mask = readSignalMask();
    defer writeSignalMask(&mask);
    const fd = io.openSignalfd(buildSignals(&.{ .URG, .WINCH })).?;
    defer io.close(fd);

    // The lowest signal comes first, whatever the order sent (`next_signal` in `kernel/signal.c`).
    try sendSignal(.WINCH);
    try sendSignal(.URG);
    var buffer: [2 * signal_record_size]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    try testing.expectEqual(2 * signal_record_size, io.take().?.result);
    try testing.expectEqual(.URG, getSignal(&buffer, 0));
    try testing.expectEqual(.WINCH, getSignal(&buffer, 1));
}

test "IO.openSignalfd when more signals wait than fit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const mask = readSignalMask();
    defer writeSignalMask(&mask);
    const fd = io.openSignalfd(buildSignals(&.{ .URG, .WINCH })).?;
    defer io.close(fd);

    try sendSignal(.URG);
    try sendSignal(.WINCH);
    // A buffer 1 byte short of two records gets only the first.
    var buffer: [2 * signal_record_size - 1]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    try testing.expectEqual(signal_record_size, io.take().?.result);
    try testing.expectEqual(.URG, getSignal(&buffer, 0));
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    try testing.expectEqual(signal_record_size, io.take().?.result);
    try testing.expectEqual(.WINCH, getSignal(&buffer, 0));
}

test "IO.openSignalfd when the buffer is too small" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const mask = readSignalMask();
    defer writeSignalMask(&mask);
    const fd = io.openSignalfd(buildSignals(&.{.URG})).?;
    defer io.close(fd);

    try sendSignal(.URG);
    var buffer: [signal_record_size]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, buffer[0 .. signal_record_size - 1]);
    io.submit();
    try testing.expectEqual(buildResultFailed(.INVAL), io.take().?.result);
    // The signal stays for the next read.
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    try testing.expectEqual(signal_record_size, io.take().?.result);
    try testing.expectEqual(.URG, getSignal(&buffer, 0));
}

test "IO.openSignalfd when a signal repeats" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const mask = readSignalMask();
    defer writeSignalMask(&mask);
    const fd = io.openSignalfd(buildSignals(&.{.URG})).?;
    defer io.close(fd);

    // A standard signal that waits takes no second copy (`legacy_queue` in `kernel/signal.c`).
    try sendSignal(.URG);
    try sendSignal(.URG);
    var buffer: [2 * signal_record_size]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, fd, &buffer);
    io.submit();
    try testing.expectEqual(signal_record_size, io.take().?.result);
}

test "IO.openSignalfd when the signals are not blocked" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const mask = readSignalMask();
    defer writeSignalMask(&mask);
    if (linux.sigismember(&mask, .URG)) return error.SkipZigTest;

    const fd = io.openSignalfd(buildSignals(&.{.URG})).?;
    defer io.close(fd);
    // The call blocks the set and leaves every other signal as it was.
    var mask_expected = mask;
    linux.sigaddset(&mask_expected, .URG);
    try testing.expectEqual(mask_expected, readSignalMask());
}

test "IO.readDeviceNumber" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    // Each line after the header names a block device and its numbers (`block/genhd.c`).
    var buffer: [4096]u8 = undefined;
    const fd = io.open("/proc/partitions").?;
    defer io.close(fd);
    const size = io.read(fd, &buffer).?;
    // With no disk, the file is empty (`show_partition_start` in `block/genhd.c`).
    if (size == 0) return error.SkipZigTest;
    // The header ends with a newline, and a full buffer can cut the last line.
    const text, _ = std.mem.cutScalarLast(u8, buffer[0..size], '\n').?;
    var lines = std.mem.splitScalar(u8, text, '\n');
    try testing.expectEqualStrings("major minor  #blocks  name", lines.next().?);
    try testing.expectEqualStrings("", lines.next().?);
    // A listed device may have no node in this `/dev`, like in a container.
    var path_buffer: [64]u8 = undefined;
    const path, const device_number = while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const major = stdx.parseDecimal(fields.next().?).?;
        const minor = stdx.parseDecimal(fields.next().?).?;
        _ = fields.next().?;
        const device_path =
            try std.mem.printSentinel(&path_buffer, "/dev/{s}", .{fields.next().?}, 0);
        const access_errno = linux.errno(linux.access(device_path, linux.F_OK));
        if (access_errno == .NOENT) continue;
        try testing.expectEqual(.SUCCESS, access_errno);
        // A device number has 12 and 20 bits (`include/linux/kdev_t.h`), so each fits a `u32`.
        break .{ device_path, DeviceNumber{ .major = @intCast(major), .minor = @intCast(minor) } };
    } else return error.SkipZigTest;
    try testing.expectEqual(device_number, io.readDeviceNumber(path));

    // The path `/dev/triedb` may be a symbolic link.
    var link_buffer: [64]u8 = undefined;
    const link = try std.mem.printSentinel(
        &link_buffer,
        "/tmp/montop-test-link-{d}",
        .{linux.getpid()},
        0,
    );
    try testing.expectEqual(.SUCCESS, linux.errno(linux.symlink(path, link)));
    defer assert(linux.errno(linux.unlink(link)) == .SUCCESS);
    try testing.expectEqual(device_number, io.readDeviceNumber(link));
}

test "IO.readDeviceNumber when the path is not a block device" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    // These are a character device, a folder, a plain file and a missing path.
    for ([_][:0]const u8{ "/dev/null", "/", "/proc/loadavg", "/proc/montop-missing" }) |path| {
        try testing.expectEqual(null, io.readDeviceNumber(path));
    }
}

test "IO.readCpuid" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    if (builtin.cpu.arch == .x86_64) {
        // A 64-bit kernel needs long mode in leaf 0x80000001 (`arch/x86/kernel/verify_cpu.S`).
        const leaf_max = io.readCpuid(0x80000000).eax;
        try testing.expect(leaf_max >= 0x80000001);
        // Long mode is bit 29 of `edx` (`std/zig/system/x86.zig`).
        try testing.expect(io.readCpuid(0x80000001).edx & (1 << 29) != 0);
        // A virtual machine may lack the brand leaves.
        if (leaf_max < 0x80000004) return;
        // The first brand leaf holds the first 16 bytes, like `AMD Ryzen 9 9955`.
        // Each register holds 4 bytes of the brand, the first in its low byte.
        const registers = io.readCpuid(0x80000002);
        var text: [16]u8 = undefined;
        const words = [_]u32{ registers.eax, registers.ebx, registers.ecx, registers.edx };
        for (words, 0..) |word, index| {
            std.mem.writeInt(u32, text[index * 4 ..][0..4], word, .little);
        }
        // The brand is printable up to its first zero, even when Intel's leading spaces fill it.
        for (std.mem.sliceTo(&text, 0)) |character| {
            try testing.expect(std.ascii.isPrint(character));
        }
    } else {
        // These are the leaves that this test and the sampler read.
        for ([_]u32{ 1, 0x80000000, 0x80000001, 0x80000002, 0x80000003, 0x80000004 }) |leaf| {
            try testing.expectEqual(
                CpuidRegisters{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 },
                io.readCpuid(leaf),
            );
        }
    }
}

test "IO.readClockMs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const first_ms = io.readClockMs();
    try testing.expect(first_ms > 0);
    try testing.expect(io.readClockMs() >= first_ms);
}

/// This opens a pseudoterminal, or skips the test where the system has none.
/// The slave is the terminal the program sees, and the master plays the user's window.
/// Opening the pair leaves the test's own terminal alone.
fn openPseudoterminal(io: *IO) !struct { master: i32, slave: i32 } {
    // The master blocks, so a read waits for bytes that the kernel passes on later.
    const master_flags: linux.O = .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true };
    const master_result = linux.open("/dev/ptmx", master_flags, 0);
    switch (linux.errno(master_result)) {
        .NOENT, .ACCES, .PERM => return error.SkipZigTest,
        else => {},
    }
    try testing.expectEqual(.SUCCESS, linux.errno(master_result));
    assert(master_result <= std.math.maxInt(i32));
    const master: i32 = @intCast(master_result);
    errdefer io.close(master);
    // A new slave is locked until the master unlocks it (`pty_set_lock` in `drivers/tty/pty.c`).
    const lock: c_int = 0;
    const lock_result = linux.ioctl(master, linux.T.IOCSPTLCK, @intFromPtr(&lock));
    try testing.expectEqual(.SUCCESS, linux.errno(lock_result));
    var number: c_uint = undefined;
    const number_result = linux.ioctl(master, linux.T.IOCGPTN, @intFromPtr(&number));
    try testing.expectEqual(.SUCCESS, linux.errno(number_result));

    var path_buffer: [32]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buffer, "/dev/pts/{d}", .{number}, 0);
    const slave_result = linux.open(path, terminal_flags, 0);
    switch (linux.errno(slave_result)) {
        .NOENT, .ACCES, .PERM => return error.SkipZigTest,
        else => {},
    }
    try testing.expectEqual(.SUCCESS, linux.errno(slave_result));
    assert(slave_result <= std.math.maxInt(i32));
    return .{ .master = master, .slave = @intCast(slave_result) };
}

/// This opens a pseudoterminal and closes its master, which hangs up the slave
/// (`pty_close` in `drivers/tty/pty.c`).
fn openHungUpPseudoterminal(io: *IO) !i32 {
    const pseudoterminal = try openPseudoterminal(io);
    io.close(pseudoterminal.master);
    return pseudoterminal.slave;
}

/// This sets the size of a pseudoterminal through its master, as a terminal window does.
fn writeDimensions(master: i32, dimensions: Dimensions) !void {
    const winsize: std.posix.winsize = .{
        .row = dimensions.row_count,
        .col = dimensions.column_count,
        .xpixel = 0,
        .ypixel = 0,
    };
    const result = linux.ioctl(master, linux.T.IOCSWINSZ, @intFromPtr(&winsize));
    try testing.expectEqual(.SUCCESS, linux.errno(result));
}

/// This forks a child that leads a new session, and returns 0 in the child.
/// The child takes `slave` as its controlling terminal when it is given
/// (`tiocsctty` in `drivers/tty/tty_jobctrl.c`).
/// The child must end with `exitChild`, so it never runs the other tests.
fn forkSession(slave: ?i32) !linux.pid_t {
    const result = linux.fork();
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    assert(result <= std.math.maxInt(linux.pid_t));
    const pid: linux.pid_t = @intCast(result);
    if (pid > 0) return pid;
    // A child leads no group, so `setsid` works (`ksys_setsid` in `kernel/sys.c`).
    assert(linux.errno(linux.setsid()) == .SUCCESS);
    if (slave) |fd| assert(linux.errno(linux.ioctl(fd, linux.T.IOCSCTTY, 0)) == .SUCCESS);
    return pid;
}

/// This ends the child with status 0 when its check passed.
fn exitChild(is_passed: bool) noreturn {
    linux.exit_group(if (is_passed) 0 else 1);
}

/// This waits for the child and checks that it ended with status 0.
fn expectChildPassed(pid: linux.pid_t) !void {
    assert(pid > 0);
    var status: i32 = undefined;
    const result = linux.waitpid(pid, &status, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    try testing.expect(linux.W.IFEXITED(@bitCast(status)));
    try testing.expectEqual(0, linux.W.EXITSTATUS(@bitCast(status)));
}

test "IO.openTerminal" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);
    const dimensions: Dimensions = .{ .row_count = 50, .column_count = 132 };
    try writeDimensions(pseudoterminal.master, dimensions);

    // The size shows that `/dev/tty` opened the pseudoterminal.
    const pid = try forkSession(pseudoterminal.slave);
    if (pid == 0) {
        const fd = io.openTerminal() orelse exitChild(false);
        exitChild(std.meta.eql(io.readDimensions(fd), dimensions));
    }
    try expectChildPassed(pid);
}

test "IO.openTerminal when the process has no terminal" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();

    const pid = try forkSession(null);
    if (pid == 0) exitChild(io.openTerminal() == null);
    try expectChildPassed(pid);
}

test "IO.readDimensions" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    // A new pseudoterminal has no size until its window sets one.
    const dimensions_new: Dimensions = .{ .row_count = 0, .column_count = 0 };
    try testing.expectEqual(dimensions_new, io.readDimensions(pseudoterminal.slave));
    const dimensions: Dimensions = .{ .row_count = 50, .column_count = 132 };
    try writeDimensions(pseudoterminal.master, dimensions);
    try testing.expectEqual(dimensions, io.readDimensions(pseudoterminal.slave));
}

test "IO.readDimensions when the terminal hangs up" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const slave = try openHungUpPseudoterminal(&io);
    defer io.close(slave);

    try testing.expectEqual(null, io.readDimensions(slave));
}

test "IO.readForeground" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    // A session leader that takes a terminal puts its group in the foreground.
    const pid = try forkSession(pseudoterminal.slave);
    if (pid == 0) exitChild(io.readForeground(pseudoterminal.slave) orelse false);
    try expectChildPassed(pid);
}

test "IO.readForeground when no group is in the foreground" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    // The master reads the foreground group of the slave, which no session holds.
    // A slave with no foreground group reads as 0 (`tiocgpgrp` in `drivers/tty/tty_jobctrl.c`).
    try testing.expectEqual(false, io.readForeground(pseudoterminal.master));
}

test "IO.readForeground when the terminal is not the controlling terminal" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    try testing.expectEqual(null, io.readForeground(pseudoterminal.slave));
}

test "IO.readForeground when the terminal hangs up" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const slave = try openHungUpPseudoterminal(&io);
    defer io.close(slave);

    try testing.expectEqual(null, io.readForeground(slave));
}

test "IO.readTermios" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    // A new terminal reads lines and echoes (`tty_std_termios` in `drivers/tty/tty_io.c`).
    const termios = io.readTermios(pseudoterminal.slave).?;
    try testing.expect(termios.lflag.ICANON);
    try testing.expect(termios.lflag.ECHO);
    try testing.expectEqual(std.mem.zeroes(linux.speed_t), termios.ispeed);
    try testing.expectEqual(std.mem.zeroes(linux.speed_t), termios.ospeed);
}

test "IO.readTermios when the terminal hangs up" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const slave = try openHungUpPseudoterminal(&io);
    defer io.close(slave);

    try testing.expectEqual(null, io.readTermios(slave));
}

test "IO.writeTermios" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    var termios = io.readTermios(pseudoterminal.slave).?;
    termios.lflag.ICANON = false;
    termios.lflag.ECHO = false;
    io.writeTermios(pseudoterminal.slave, termios);
    try testing.expectEqual(termios, io.readTermios(pseudoterminal.slave).?);
}

test "IO.writeTermios when the terminal hangs up" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const slave = try openHungUpPseudoterminal(&io);
    defer io.close(slave);

    // The call must not crash on a hung up terminal.
    io.writeTermios(slave, std.mem.zeroes(linux.termios));
}

test "IO.discardTerminalOutput" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    const flags: linux.O = .{ .ACCMODE = .RDWR, .NONBLOCK = true };
    const flags_bits: u32 = @bitCast(flags);
    const flags_result = linux.fcntl(pseudoterminal.master, linux.F.SETFL, flags_bits);
    try testing.expectEqual(.SUCCESS, linux.errno(flags_result));
    const packet: c_int = 1;
    const packet_result = linux.ioctl(pseudoterminal.master, linux.T.IOCPKT, @intFromPtr(&packet));
    try testing.expectEqual(.SUCCESS, linux.errno(packet_result));

    // In packet mode a discard sends one status byte (`pty_flush_buffer` in `drivers/tty/pty.c`).
    io.discardTerminalOutput(pseudoterminal.slave);
    var buffer: [8]u8 = undefined;
    const result = linux.read(pseudoterminal.master, &buffer, buffer.len);
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    try testing.expectEqualSlices(u8, &.{linux.T.IOCPKT_FLUSHWRITE}, buffer[0..result]);
}

test "IO.discardTerminalOutput when the terminal hangs up" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const slave = try openHungUpPseudoterminal(&io);
    defer io.close(slave);

    // The call must not crash on a hung up terminal.
    io.discardTerminalOutput(slave);
}

test "IO.writeTerminal" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    try testing.expectEqual(3, io.writeTerminal(pseudoterminal.slave, "abc"));
    var buffer: [8]u8 = undefined;
    const result = linux.read(pseudoterminal.master, &buffer, buffer.len);
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    try testing.expectEqualStrings("abc", buffer[0..result]);
}

test "IO.writeTerminal when the terminal is full" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    // A full terminal makes the write fail instead of waiting.
    const buffer: [4096]u8 = @splat('a');
    try testing.expectEqual(buffer.len, io.writeTerminal(pseudoterminal.slave, &buffer));
    // The 64 writes give 256 KiB, and a pseudoterminal holds about 12 KiB (`pty_common_install`).
    for (0..64) |_| {
        if (io.writeTerminal(pseudoterminal.slave, &buffer) == null) break;
    } else return error.TestUnexpectedResult;
}

test "IO.writeTerminal when the terminal hangs up" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const slave = try openHungUpPseudoterminal(&io);
    defer io.close(slave);

    try testing.expectEqual(null, io.writeTerminal(slave, "abc"));
}

test "IO.queueRead when the file is a terminal" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    var buffer: [8]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, pseudoterminal.slave, &buffer);
    io.submit();
    try testing.expectEqual(0, io.queued_count);
    try testing.expectEqual(null, io.take());
    try expectNoWorker(&io);
    // A new terminal reads whole lines, so the newline ends the read (`drivers/tty/n_tty.c`).
    try writeBytes(pseudoterminal.master, "abc\n");
    const completion = try testTake(&io);
    try expectNoWorker(&io);
    try testing.expectEqual(4, completion.result);
    try testing.expectEqualStrings("abc\n", buffer[0..4]);
}

test "IO.queueRead when the terminal hangs up" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.slave);

    var buffer: [8]u8 = undefined;
    {
        errdefer io.close(pseudoterminal.master);
        io.queueRead(.{ .operation = .file_read }, pseudoterminal.slave, &buffer);
        io.submit();
        try testing.expectEqual(0, io.queued_count);
        try testing.expectEqual(null, io.take());
    }
    // The hang up wakes the read, which gives 0 (`hung_up_tty_read` in `drivers/tty/tty_io.c`).
    io.close(pseudoterminal.master);
    try testing.expectEqual(0, (try testTake(&io)).result);
    try expectNoWorker(&io);
}

/// This forks a child that leads a new process group in the caller's session.
/// It returns 0 in the child.
/// The terminal keeps the caller's group in the foreground.
fn forkGroup() !linux.pid_t {
    const result = linux.fork();
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    assert(result <= std.math.maxInt(linux.pid_t));
    const pid: linux.pid_t = @intCast(result);
    if (pid > 0) return pid;
    // A child leads no session, so it may start a group (`sys_setpgid` in `kernel/sys.c`).
    assert(linux.errno(linux.setpgid(0, 0)) == .SUCCESS);
    return pid;
}

test "IO.queueRead when the terminal is in the background" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);
    // A line is ready, so only the background fails the read.
    try writeBytes(pseudoterminal.master, "abc\n");

    const pid = try forkSession(pseudoterminal.slave);
    if (pid == 0) {
        const pid_background = forkGroup() catch exitChild(false);
        if (pid_background == 0) {
            // With `SIGTTIN` blocked a background read fails (`__tty_check_change`).
            const signals = buildSignals(&.{.TTIN});
            assert(linux.errno(linux.sigprocmask(linux.SIG.BLOCK, &signals, null)) == .SUCCESS);
            // The child makes its own ring, as it shares the memory of the test's ring.
            var io_background = IO.init() catch exitChild(false);
            var buffer: [8]u8 = undefined;
            io_background.queueRead(.{ .operation = .file_read }, pseudoterminal.slave, &buffer);
            io_background.submit();
            const completion = io_background.take() orelse exitChild(false);
            exitChild(completion.result == buildResultFailed(.IO));
        }
        expectChildPassed(pid_background) catch exitChild(false);
        exitChild(true);
    }
    try expectChildPassed(pid);
}

test "IO.queueWrite when the file is a terminal" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    io.queueWrite(.{ .operation = .line_write }, pseudoterminal.slave, "abc");
    io.submit();
    // A terminal with room takes the bytes at the submit.
    try testing.expectEqual(3, io.take().?.result);
    try expectNoWorker(&io);
    var buffer: [8]u8 = undefined;
    const result = linux.read(pseudoterminal.master, &buffer, buffer.len);
    try testing.expectEqual(.SUCCESS, linux.errno(result));
    try testing.expectEqualStrings("abc", buffer[0..result]);
}

/// This writes the bytes to the slave through the ring until a write waits for room.
/// A pseudoterminal holds about 12 KiB (`pty_common_install`), so the 64 writes of 4 KiB fill it.
fn fillPseudoterminal(io: *IO, slave: i32, bytes: *const [4096]u8) !void {
    for (0..64) |_| {
        io.queueWrite(.{ .operation = .line_write }, slave, bytes);
        io.submit();
        try testing.expectEqual(0, io.queued_count);
        const completion = io.take() orelse return;
        try testing.expectEqual(.line_write, completion.user_data.operation);
        try testing.expect(completion.result > 0);
    }
    return error.TestUnexpectedResult;
}

test "IO.queueWrite when the terminal is full" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);
    // The master reads without waiting, so the loop below cannot hang.
    const flags: linux.O = .{ .ACCMODE = .RDWR, .NONBLOCK = true };
    const flags_bits: u32 = @bitCast(flags);
    const flags_result = linux.fcntl(pseudoterminal.master, linux.F.SETFL, flags_bits);
    try testing.expectEqual(.SUCCESS, linux.errno(flags_result));

    const bytes: [4096]u8 = @splat('a');
    try fillPseudoterminal(&io, pseudoterminal.slave, &bytes);
    try expectNoWorker(&io);
    // A read of the master wakes the write (`n_tty_check_unthrottle` in `drivers/tty/n_tty.c`).
    var buffer: [4096]u8 = undefined;
    const completion = for (0..10) |_| {
        const errno = linux.errno(linux.read(pseudoterminal.master, &buffer, buffer.len));
        try testing.expect(errno == .SUCCESS or errno == .AGAIN);
        io.submitAndWait(constants.tick_ms);
        if (io.take()) |completion| break completion;
    } else return error.TestUnexpectedResult;
    try expectNoWorker(&io);
    try testing.expectEqual(.line_write, completion.user_data.operation);
    try testing.expect(completion.result > 0);
}

test "IO.queueWrite when the terminal hangs up" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const slave = try openHungUpPseudoterminal(&io);
    defer io.close(slave);

    io.queueWrite(.{ .operation = .line_write }, slave, "abc");
    io.submit();
    try testing.expectEqual(buildResultFailed(.IO), io.take().?.result);
    try expectNoWorker(&io);
}

test "IO.queueWrite when the terminal is in the background" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    const pid = try forkSession(pseudoterminal.slave);
    if (pid == 0) {
        const pid_background = forkGroup() catch exitChild(false);
        if (pid_background == 0) {
            // The child makes its own ring, as it shares the memory of the test's ring.
            var io_background = IO.init() catch exitChild(false);
            // With `TOSTOP` off a background write works (`n_tty_write` in `drivers/tty/n_tty.c`).
            io_background.queueWrite(.{ .operation = .line_write }, pseudoterminal.slave, "abc");
            io_background.submit();
            const completion = io_background.take() orelse exitChild(false);
            expectNoWorker(&io_background) catch exitChild(false);
            exitChild(completion.result == 3);
        }
        expectChildPassed(pid_background) catch exitChild(false);
        exitChild(true);
    }
    try expectChildPassed(pid);
}

test "IO.cancelSync when a terminal read and a terminal write wait" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var io = try testInit();
    defer io.deinit();
    const pseudoterminal = try openPseudoterminal(&io);
    defer io.close(pseudoterminal.master);
    defer io.close(pseudoterminal.slave);

    var buffer: [8]u8 = undefined;
    io.queueRead(.{ .operation = .file_read }, pseudoterminal.slave, &buffer);
    const bytes: [4096]u8 = @splat('a');
    try fillPseudoterminal(&io, pseudoterminal.slave, &bytes);
    try testing.expectEqual(2, io.in_flight_count);
    io.cancelSync(pseudoterminal.slave);
    // Both completions are posted when the call returns, in either order.
    const first = io.take().?;
    const second = io.take().?;
    try expectNoWorker(&io);
    try testing.expectEqual(buildResultFailed(.CANCELED), first.result);
    try testing.expectEqual(buildResultFailed(.CANCELED), second.result);
    try testing.expect(first.user_data.operation != second.user_data.operation);
    try testing.expectEqual(null, io.take());
    try testing.expectEqual(0, io.in_flight_count);
}
