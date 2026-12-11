//! This reads the machine's files every tick and makes a `Sample` from them.
//! At startup it also reads the CPU model.
//! At startup it also finds the CPU temperature file.
//! At startup it also reads each online CPU's frequency placeholders and opens its frequency file.
//! At startup it also finds the Triedb disk.
//! At startup it also finds the interface of the default route.
//! It also reads the cgroup files of the Monad services.
//! It learns of started services by inotify.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const cpu = @import("cpu.zig");
const memory = @import("memory.zig");
const network = @import("network.zig");
const triedb = @import("triedb.zig");
const service = @import("service.zig");
const stdx = @import("stdx.zig");
const Sample = @import("history.zig").Sample;
const UnitReading = @import("history.zig").UnitReading;
const Unit = service.Unit;
const UserData = @import("io.zig").UserData;
const Completion = @import("io.zig").Completion;

/// This is the longest `cpu` or `cpuN` line of `/proc/stat` (`fs/proc/stat.c`).
/// It starts with `cpu127`.
/// Each of its 10 numbers has up to 20 digits.
pub const proc_stat_line_size_max = "cpu127".len + 10 * (" ".len + 20) + "\n".len;

/// This is the most bytes of `/proc/stat` that one read copies.
/// It holds the `cpu` line, 128 `cpuN` lines and the start of the `intr` line.
/// The next smaller power of two is too small.
pub const proc_stat_size_max = 32 * stdx.KiB;

comptime {
    const size_max = (cpu.cpu_count_max + 1) * proc_stat_line_size_max + "intr ".len;
    assert(size_max <= proc_stat_size_max);
    // This shows that no smaller power of two holds them.
    assert(size_max > proc_stat_size_max / 2);
}

/// This is the most bytes of `/proc/loadavg` that one read copies.
/// It is the smallest power of two that holds the widest line the field types allow.
pub const loadavg_size_max = 128;

comptime {
    // The kernel writes 3 loads as `%lu.%02lu`, then `%u/%d %d` (`fs/proc/loadavg.c`).
    // Linux stores each load in a 64-bit `unsigned long` on x86_64.
    // The `LOAD_INT` macro shifts it right by 11 bits.
    // The `LOAD_FRAC` macro gives a value from 0 to 99 (`include/linux/sched/loadavg.h`).
    const load = std.fmt.comptimePrint("{d}.99", .{std.math.maxInt(u64) >> 11});
    const unsigned = std.fmt.comptimePrint("{d}", .{std.math.maxInt(u32)});
    const signed = std.fmt.comptimePrint("{d}", .{std.math.minInt(i32)});
    const line = load ++ " " ++ load ++ " " ++ load ++ " " ++ unsigned ++ "/" ++ signed ++ " " ++
        signed ++ "\n";
    assert(line.len <= loadavg_size_max);
    // This shows that no smaller power of two holds the bound.
    assert(line.len > loadavg_size_max / 2);
}

/// This is the most bytes of `/proc/meminfo` that one read copies.
/// It is the smallest power of two that holds the widest text the line limits allow.
pub const meminfo_size_max = 4 * stdx.KiB;

comptime {
    // On x86_64, Linux 6.17 writes at most 49 lines in `fs/proc/meminfo.c`.
    // It writes at most 1 in `mm/memtest.c` and 6 in `mm/hugetlb.c`.
    // It writes at most 3 in `arch/x86/mm/pat/set_memory.c`.
    const line_count_max = 49 + 1 + 6 + 3;
    // No text before a number is longer than `HardwareCorrupted: `.
    // Each number is a 64-bit `unsigned long` on x86_64.
    const digit_count_max = std.fmt.count("{d}", .{std.math.maxInt(u64)});
    const size_max = line_count_max * ("HardwareCorrupted: ".len + digit_count_max + " kB\n".len);
    assert(size_max <= meminfo_size_max);
    // This shows that no smaller power of two holds the bound.
    assert(size_max > meminfo_size_max / 2);
}

/// This is the most bytes of a file with one 64-bit number that one read copies.
/// It is the smallest power of two that holds the widest number line.
const number_size_max = 32;

comptime {
    // Linux writes a temperature with `%ld` (`drivers/hwmon/hwmon.c`).
    const temperature_line = std.fmt.comptimePrint("{d}\n", .{std.math.minInt(i64)});
    // Linux writes a free hugepage count with `%lu` (`mm/hugetlb.c`).
    const count_line = std.fmt.comptimePrint("{d}\n", .{std.math.maxInt(u64)});
    // Linux writes `pids.current` with `%lld` (`cgroup_seqfile_show` in `kernel/cgroup/cgroup.c`).
    const pids_current_line = std.fmt.comptimePrint("{d}\n", .{std.math.minInt(i64)});
    const line_size_max = @max(temperature_line.len, count_line.len, pids_current_line.len);
    assert(line_size_max <= number_size_max);
    // This shows that no smaller power of two holds the bound.
    assert(line_size_max > number_size_max / 2);
}

/// This is the most bytes of a block device's `stat` that one read copies.
/// It is the smallest power of two that holds the widest line the field types allow.
pub const disk_stat_size_max = 512;

comptime {
    // Linux writes 17 numbers with a space between each, then a newline (`block/genhd.c`).
    // Ten are an `unsigned long` or `unsigned long long`, 64 bits on x86_64.
    // Seven are an `unsigned int`, 32 bits.
    // Linux pads each number to 8 columns.
    // The widest numbers are longer, so the padding adds no byte.
    const wide_digit_count_max = std.fmt.count("{d}", .{std.math.maxInt(u64)});
    const narrow_digit_count_max = std.fmt.count("{d}", .{std.math.maxInt(u32)});
    const line_size_max = 10 * wide_digit_count_max + 7 * narrow_digit_count_max +
        16 * " ".len + "\n".len;
    assert(line_size_max <= disk_stat_size_max);
    // This shows that no smaller power of two holds the bound.
    assert(line_size_max > disk_stat_size_max / 2);
}

/// This is the most bytes of `/proc/net/dev` that one read copies.
/// It is one page, 4 KiB on x86_64.
/// A read gives whole lines up to one page (`seq_read_iter` in `fs/seq_file.c`).
/// So a line past the first page is never seen, and its counters read as `null`.
pub const net_dev_size_max = 4 * stdx.KiB;

/// This is the `stat` file of a block device, by its major and minor numbers.
/// Linux links the device under `/sys/dev/block` (`device_add` in `drivers/base/core.c`).
const disk_stat_path_format = "/sys/dev/block/{d}:{d}/stat";

/// This is the lowest CPU family whose temperature the sampler reads.
/// Family 19h holds the Zen 3 CPUs (`drivers/hwmon/k10temp.c`).
/// Some older CPUs show Tctl with an offset (`tctl_offset_table` in the same file).
/// The k10temp driver also serves older AMD and Hygon CPUs (`k10temp_id_table`).
/// So the sampler shows `null` for every older family.
const cpu_family_min = 0x19;

/// This is the path of the Tctl of AMD node 0, PCI device `0000:00:18.3`.
/// It has the hwmon number to fill in.
/// AMD puts node N at PCI slot 0x18 + N on bus 0 (`arch/x86/kernel/amd_node.c`).
/// The path exists only while k10temp is bound to the device (`drivers/base/dd.c`).
/// Linux puts a hwmon device in a `hwmon` folder under its PCI device (`drivers/base/core.c`).
const cpu_temperature_path_format =
    "/sys/bus/pci/drivers/k10temp/0000:00:18.3/hwmon/hwmon{d}/temp1_input";

/// This is the folder of the k10temp device of AMD node 1, PCI device `0000:00:19.3`.
/// With it, the Tctl of AMD node 0 covers only part of the machine.
/// So the sampler shows `null`.
const k10temp_node_1_path = "/sys/bus/pci/drivers/k10temp/0000:00:19.3";

/// This is the number of hwmon devices the sampler tries, from `hwmon0` to `hwmon127`.
/// A device at `hwmon128` or above is not seen.
/// Linux gives each device the lowest free number (`drivers/hwmon/hwmon.c`).
/// So it gives `hwmon128` only while 128 devices hold the lower numbers.
/// The search costs at most 128 `open` calls at startup.
pub const hwmon_count_max = 128;

/// This is the most bytes of a path that the sampler makes, with its final zero.
/// It is the smallest power of two that holds the longest path.
const sysfs_path_size_max = 128;

comptime {
    const path = std.fmt.comptimePrint(cpu_temperature_path_format, .{hwmon_count_max - 1});
    assert(path.len < sysfs_path_size_max);
    // This shows that no smaller power of two holds the path and its zero.
    assert(path.len >= sysfs_path_size_max / 2);
}

/// This is the most bytes of a cpufreq file that one read copies.
/// It is the smallest power of two that holds the widest number line.
const cpu_frequency_size_max = 16;

comptime {
    // Linux writes a frequency with `%u` (`drivers/cpufreq/cpufreq.c`).
    const line = std.fmt.comptimePrint("{d}\n", .{std.math.maxInt(u32)});
    assert(line.len <= cpu_frequency_size_max);
    // This shows that no smaller power of two holds the bound.
    assert(line.len > cpu_frequency_size_max / 2);
}

/// This is the only cpufreq driver whose idle readings are known (`cpu.FrequencyPlaceholders`).
/// Linux writes the name with `%s\n` (`drivers/cpufreq/cpufreq.c`).
const cpu_frequency_driver = "amd-pstate-epp\n";

/// This uses `cpuN/cpufreq`, which keeps each reading paired with CPU N's busy time.
const cpufreq_path_format = "/sys/devices/system/cpu/cpu{d}/cpufreq/{s}";

/// These are the CPUID leaves of the brand, 16 bytes each (`arch/x86/kernel/cpu/common.c`).
const brand_leaves = [_]u32{ 0x80000002, 0x80000003, 0x80000004 };

comptime {
    assert(brand_leaves.len * 16 == cpu.brand_size_max);
}

/// This is the folder of every Monad unit's cgroup.
/// Systemd makes a service's cgroup in `system.slice`, unless the unit sets `Slice=`
/// (`man 5 systemd.resource-control`).
/// No Monad unit sets it (`debian/usr/lib/systemd/system/` in monad-bft).
pub const cgroup_system_slice_path = "/sys/fs/cgroup/system.slice";

/// This names each cgroup file read for each unit, in slot order.
pub const CgroupFileKind = enum {
    cpu_stat,
    memory_stat,
    pids_current,

    pub const count = std.enums.values(CgroupFileKind).len;

    pub fn name(file: CgroupFileKind) [:0]const u8 {
        return switch (file) {
            .cpu_stat => "cpu.stat",
            .memory_stat => "memory.stat",
            .pids_current => "pids.current",
        };
    }
};

/// This is the path of each file of each unit, in the order of `CgroupFileKind`.
const cgroup_paths: std.EnumArray(Unit, [CgroupFileKind.count][:0]const u8) = paths: {
    var paths: std.EnumArray(Unit, [CgroupFileKind.count][:0]const u8) = undefined;
    for (std.enums.values(Unit)) |unit| {
        // The watch of `system.slice` sees only a folder made directly in it.
        assert(std.mem.findScalar(u8, unit.name(), '/') == null);
        for (std.enums.values(CgroupFileKind), paths.getPtr(unit)) |file, *path| {
            path.* = std.fmt.comptimePrint(
                cgroup_system_slice_path ++ "/{s}.service/{s}",
                .{ unit.name(), file.name() },
            );
        }
    }
    break :paths paths;
};

/// This is the number of deadlines that try to open a unit's files after an event or a scan.
/// A controller turned on after the folder is made adds its files later
/// (`cgroup_apply_control_enable` in `kernel/cgroup/cgroup.c`).
/// Four deadlines give such a controller 1 s.
pub const cgroup_open_try_count_max = 4;

comptime {
    assert(cgroup_open_try_count_max * constants.tick_ms == std.time.ms_per_s);
}

/// This is the most bytes of a unit's `cpu.stat` that one read copies.
/// It is the smallest power of two that holds the bound below.
pub const cgroup_cpu_stat_size_max = 512;

comptime {
    // Linux 6.8 to 6.17 writes at most 10 lines, with `core_sched.force_idle_usec` the longest key.
    // The 4 lines `usage_usec`, `user_usec`, `system_usec` and `nice_usec` are in
    // `cgroup_base_stat_cputime_show` in `kernel/cgroup/rstat.c`.
    // The 1 line `core_sched.force_idle_usec` is in the same file, with `CONFIG_SCHED_CORE`.
    // The 5 lines of the cpu controller are in `cpu_extra_stat_show` in `kernel/sched/core.c`.
    const line_count_max = 4 + 1 + 5;
    const digit_count_max = std.fmt.count("{d}", .{std.math.maxInt(u64)});
    const size_max = line_count_max * ("core_sched.force_idle_usec ".len + digit_count_max + 1);
    assert(size_max <= cgroup_cpu_stat_size_max);
    // This shows that no smaller power of two holds the bound.
    assert(size_max > cgroup_cpu_stat_size_max / 2);
}

/// This is the most bytes of a unit's `memory.stat` that one read copies.
/// Linux writes it into one 4 KiB buffer (`memory_stat_show` in `mm/memcontrol.c`).
/// That is `PAGE_SIZE` in 6.8 and `SEQ_BUF_SIZE` in 6.17.
pub const cgroup_memory_stat_size_max = 4 * stdx.KiB;

/// This names each kind of file that has slots in `Sampler.files`.
/// A kind has one file or more.
/// The slots follow this order.
const FileKind = enum {
    proc_stat,
    loadavg,
    cpu_temperature,
    meminfo,
    free_hugepages_2mib,
    free_hugepages_1gib,
    disk_stat,
    net_dev,
    /// CPU n's `scaling_cur_freq` is file n of this kind.
    cpu_frequency,
    /// Each unit has its `CgroupFileKind` files side by side, in unit order.
    cgroup,

    fn count(kind: FileKind) u32 {
        return switch (kind) {
            .proc_stat,
            .loadavg,
            .cpu_temperature,
            .meminfo,
            .free_hugepages_2mib,
            .free_hugepages_1gib,
            .disk_stat,
            .net_dev,
            => 1,
            .cpu_frequency => cpu.cpu_count_max,
            .cgroup => service.service_count * CgroupFileKind.count,
        };
    }

    /// This is the sum of the counts of the kinds before it.
    fn calculateSlotFirst(kind: FileKind) u32 {
        var slot: u32 = 0;
        for (std.enums.values(FileKind)) |before| {
            if (before == kind) break;
            slot += before.count();
        }
        return slot;
    }
};

/// This is the most files a tick can read.
const file_count_max = sum: {
    var sum: u32 = 0;
    for (std.enums.values(FileKind)) |kind| sum += kind.count();
    break :sum sum;
};

comptime {
    // A slot is a `u16` in `UserData`.
    assert(file_count_max <= std.math.maxInt(u16));
    // A tick queues at most one read per file, and the inotify read.
    assert(file_count_max + 1 <= constants.submission_entry_count);
    // `completeFile` takes each slot from `calculateSlotFirst` on as a cgroup file.
    assert(FileKind.cgroup.calculateSlotFirst() + FileKind.cgroup.count() == file_count_max);
}

fn formatCpufreqPath(
    path_buffer: *[sysfs_path_size_max]u8,
    cpu_number: usize,
    comptime name: []const u8,
) [:0]const u8 {
    assert(cpu_number < cpu.cpu_count_max);
    comptime assert(
        std.fmt.count(cpufreq_path_format, .{ cpu.cpu_count_max - 1, name }) < sysfs_path_size_max,
    );
    // The asserts above show that the path and its zero fit.
    return std.mem.printSentinel(path_buffer, cpufreq_path_format, .{ cpu_number, name }, 0) catch
        unreachable;
}

/// This makes the sampler for one IO, like `io_linux.IO` or `io_simulated.IO`.
pub fn SamplerType(comptime IO: type) type {
    return struct {
        const Sampler = @This();

        /// This is one file, kept open and read from offset 0 every tick.
        pub const File = struct {
            /// This holds the file number while the file is open.
            /// An idle file holds the size of its last read until `sample` takes it.
            /// The size is `null` when the read gave no value.
            state: union(enum) {
                closed,
                idle: struct { fd: i32, size: ?u32 },
                reading: i32,
            },
            buffer: []u8,

            comptime {
                assert(@sizeOf(File) == 32);
            }

            /// This leaves the file closed when the open fails.
            fn open(file: *File, io: *IO, path: [:0]const u8) void {
                assert(file.state == .closed);
                const fd = io.open(path) orelse return;
                assert(fd >= 0);
                file.state = .{ .idle = .{ .fd = fd, .size = null } };
            }

            fn close(file: *File, io: *IO) void {
                assert(file.state == .idle);
                io.close(file.state.idle.fd);
                file.state = .closed;
            }

            /// This queues a read of an idle file.
            /// A closed file, or one whose read is still pending, gives no value this tick.
            fn queue(file: *File, io: *IO, user_data: UserData) void {
                switch (file.state) {
                    .closed, .reading => {},
                    .idle => |idle| {
                        // The last `sample` took the bytes, or the read gave none.
                        assert(idle.size == null);
                        io.queueRead(user_data, idle.fd, file.buffer);
                        file.state = .{ .reading = idle.fd };
                    },
                }
            }

            /// This takes the result of the file's read.
            /// An error gives no value.
            /// A read queued in an earlier tick gives no value.
            fn complete(file: *File, options: struct { result: i32, is_current: bool }) void {
                assert(file.state == .reading);
                const fd = file.state.reading;
                // A negative result is an errno, so `cast` gives `null`.
                const size = if (options.is_current) std.math.cast(u32, options.result) else null;
                if (size) |value| assert(value <= file.buffer.len);
                file.state = .{ .idle = .{ .fd = fd, .size = size } };
            }

            /// This returns the bytes of the last read once.
            /// A full buffer may hold a cut file, and the parser judges it.
            fn takeText(file: *File) ?[]const u8 {
                switch (file.state) {
                    .closed, .reading => return null,
                    .idle => |*idle| {
                        const size = idle.size orelse return null;
                        idle.size = null;
                        return file.buffer[0..size];
                    },
                }
            }
        };

        files: [file_count_max]File,
        proc_stat_buffer: [proc_stat_size_max]u8,
        loadavg_buffer: [loadavg_size_max]u8,
        cpu_temperature_buffer: [number_size_max]u8,
        meminfo_buffer: [meminfo_size_max]u8,
        free_hugepages_2mib_buffer: [number_size_max]u8,
        free_hugepages_1gib_buffer: [number_size_max]u8,
        disk_stat_buffer: [disk_stat_size_max]u8,
        net_dev_buffer: [net_dev_size_max]u8,
        cpu_frequency_buffers: [cpu.cpu_count_max][cpu_frequency_size_max]u8,
        cgroup_cpu_stat_buffers: [service.service_count][cgroup_cpu_stat_size_max]u8,
        cgroup_memory_stat_buffers: [service.service_count][cgroup_memory_stat_size_max]u8,
        cgroup_pids_current_buffers: [service.service_count][number_size_max]u8,
        /// This is the inotify instance on `system.slice`, with its read.
        /// A failure closes it until the next deadline.
        cgroup_inotify: File,
        cgroup_inotify_buffer: [service.event_buffer_size]u8,
        /// This counts the deadlines left to open each unit's files.
        cgroup_open_try_counts_remaining: std.EnumArray(Unit, u32),
        /// This is the interface of the default route at startup, in `interface_name_buffer`.
        /// It is `null` when startup found none.
        interface_name: ?[]const u8,
        interface_name_buffer: [network.interface_name_size_max]u8,
        /// This points into `cpu_model_buffer`.
        cpu_model: ?[]const u8,
        cpu_model_buffer: [cpu.brand_size_max]u8,
        frequency_placeholders: [cpu.cpu_count_max]?cpu.FrequencyPlaceholders,
        /// This counts the samples taken.
        /// It is the `generation` of this tick's reads, and it wraps.
        tick: u32,

        comptime {
            assert(@sizeOf(Sampler) == 120224);
        }

        /// This fills the sampler in place, as each file's buffer points into it.
        /// The CPU model and the interface name point into it too.
        /// Each sample also points at the sampler's frequency placeholders.
        pub fn init(sampler: *Sampler, io: *IO) void {
            sampler.* = .{
                .files = undefined,
                .proc_stat_buffer = undefined,
                .loadavg_buffer = undefined,
                .cpu_temperature_buffer = undefined,
                .meminfo_buffer = undefined,
                .free_hugepages_2mib_buffer = undefined,
                .free_hugepages_1gib_buffer = undefined,
                .disk_stat_buffer = undefined,
                .net_dev_buffer = undefined,
                .cpu_frequency_buffers = undefined,
                .cgroup_cpu_stat_buffers = undefined,
                .cgroup_memory_stat_buffers = undefined,
                .cgroup_pids_current_buffers = undefined,
                .cgroup_inotify = .{ .state = .closed, .buffer = &sampler.cgroup_inotify_buffer },
                .cgroup_inotify_buffer = undefined,
                .cgroup_open_try_counts_remaining = .initFill(0),
                .interface_name = null,
                .interface_name_buffer = undefined,
                .cpu_model = undefined,
                .cpu_model_buffer = undefined,
                .frequency_placeholders = @splat(null),
                .tick = 0,
            };
            sampler.cpu_model = readCpuModel(io, &sampler.cpu_model_buffer);
            comptime assert(sampler.cpu_frequency_buffers.len == FileKind.cpu_frequency.count());
            inline for (std.enums.values(FileKind)) |kind| {
                // Neither `getFile` nor `getFiles` takes every kind.
                const slot_first = comptime kind.calculateSlotFirst();
                const files = sampler.files[slot_first..][0..comptime kind.count()];
                for (files, 0..) |*file, index| {
                    // A new kind without a buffer here fails to compile.
                    const buffer: []u8 = switch (kind) {
                        .proc_stat => &sampler.proc_stat_buffer,
                        .loadavg => &sampler.loadavg_buffer,
                        .cpu_temperature => &sampler.cpu_temperature_buffer,
                        .meminfo => &sampler.meminfo_buffer,
                        .free_hugepages_2mib => &sampler.free_hugepages_2mib_buffer,
                        .free_hugepages_1gib => &sampler.free_hugepages_1gib_buffer,
                        .disk_stat => &sampler.disk_stat_buffer,
                        .net_dev => &sampler.net_dev_buffer,
                        .cpu_frequency => &sampler.cpu_frequency_buffers[index],
                        .cgroup => buffer: {
                            const cgroup_files = comptime std.enums.values(CgroupFileKind);
                            const unit_index = index / CgroupFileKind.count;
                            break :buffer switch (cgroup_files[index % CgroupFileKind.count]) {
                                .cpu_stat => &sampler.cgroup_cpu_stat_buffers[unit_index],
                                .memory_stat => &sampler.cgroup_memory_stat_buffers[unit_index],
                                .pids_current => &sampler.cgroup_pids_current_buffers[unit_index],
                            };
                        },
                    };
                    file.* = .{ .state = .closed, .buffer = buffer };
                }
            }
            sampler.openFiles(io);
        }

        /// This opens each file that the sampler reads every tick.
        /// A file that cannot open stays closed for the run.
        fn openFiles(sampler: *Sampler, io: *IO) void {
            sampler.getFile(.proc_stat).open(io, "/proc/stat");
            sampler.getFile(.loadavg).open(io, "/proc/loadavg");
            openCpuTemperature(io, sampler.getFile(.cpu_temperature));
            sampler.getFile(.meminfo).open(io, "/proc/meminfo");
            // Linux creates these system-wide folders at boot (`mm/hugetlb.c`).
            sampler.getFile(.free_hugepages_2mib).open(
                io,
                "/sys/kernel/mm/hugepages/hugepages-2048kB/free_hugepages",
            );
            sampler.getFile(.free_hugepages_1gib).open(
                io,
                "/sys/kernel/mm/hugepages/hugepages-1048576kB/free_hugepages",
            );
            openDiskStat(io, sampler.getFile(.disk_stat));
            sampler.openNetDev(io);
            sampler.openCpuFrequencies(io);
        }

        /// This returns the file of a kind with one file.
        pub fn getFile(sampler: *Sampler, comptime kind: FileKind) *File {
            comptime assert(kind.count() == 1);
            return &sampler.files[comptime kind.calculateSlotFirst()];
        }

        /// This returns the files of a kind with more than one file.
        fn getFiles(sampler: *Sampler, comptime kind: FileKind) *[kind.count()]File {
            comptime assert(kind.count() > 1);
            return sampler.files[comptime kind.calculateSlotFirst()..][0..comptime kind.count()];
        }

        /// This returns the files of a unit, in the order of `CgroupFileKind`.
        pub fn getFilesForUnit(sampler: *Sampler, unit: Unit) *[CgroupFileKind.count]File {
            return sampler.files[calculateSlotFirstForUnit(unit)..][0..CgroupFileKind.count];
        }

        /// This returns the slot of the unit's first file, its `cpu.stat`.
        pub fn calculateSlotFirstForUnit(unit: Unit) usize {
            const slot_first = comptime FileKind.cgroup.calculateSlotFirst();
            const offset = @as(usize, @backingInt(unit)) * CgroupFileKind.count;
            return slot_first + offset;
        }

        /// This reads the CPU model from the CPUID brand.
        /// Linux reads the brand the same way (`get_model_name` in `arch/x86/kernel/cpu/common.c`).
        /// It is `null` without the brand leaves, like on a CPU that is not x86_64.
        /// It is also `null` when the brand has no model.
        fn readCpuModel(io: *IO, cpu_model_buffer: *[cpu.brand_size_max]u8) ?[]const u8 {
            // Leaf 0x80000000 gives the highest extended leaf in `eax`.
            if (io.readCpuid(0x80000000).eax < brand_leaves[brand_leaves.len - 1]) return null;
            var brand: [cpu.brand_size_max]u8 = undefined;
            for (brand_leaves, 0..) |leaf, leaf_index| {
                const registers = io.readCpuid(leaf);
                // Each register holds 4 bytes of the brand, the first in its low byte.
                const words = [_]u32{ registers.eax, registers.ebx, registers.ecx, registers.edx };
                for (words, 0..) |word, word_index| {
                    const offset = leaf_index * 16 + word_index * 4;
                    std.mem.writeInt(u32, brand[offset..][0..4], word, .little);
                }
            }
            return cpu.parseModel(&brand, cpu_model_buffer);
        }

        /// This reads the CPU family from `eax` of CPUID leaf 1 (`arch/x86/kernel/cpu/common.c`).
        /// Linux computes it the same way (`x86_family` in `arch/x86/lib/cpu.c`).
        /// It is 0 on a CPU that is not x86_64.
        fn readCpuFamily(io: *IO) u32 {
            const signature = io.readCpuid(1).eax;
            const family = (signature >> 8) & 0xf;
            if (family != 0xf) return family;
            return family + ((signature >> 20) & 0xff);
        }

        /// This opens the Tctl file of AMD node 0, or leaves it closed for the run.
        fn openCpuTemperature(io: *IO, file: *File) void {
            assert(file.state == .closed);
            if (readCpuFamily(io) < cpu_family_min) return;
            if (io.open(k10temp_node_1_path)) |fd| {
                io.close(fd);
                return;
            }
            for (0..hwmon_count_max) |hwmon| {
                var path_buffer: [sysfs_path_size_max]u8 = undefined;
                // The asserts after `sysfs_path_size_max` show that the path and its zero fit.
                const path = std.mem.printSentinel(
                    &path_buffer,
                    cpu_temperature_path_format,
                    .{hwmon},
                    0,
                ) catch unreachable;
                file.open(io, path);
                if (file.state == .idle) return;
            }
        }

        /// This opens the `stat` of the Triedb disk, or leaves it closed for the run.
        /// The Monad services open `/dev/triedb` (`monad-execution.service` in monad-bft).
        fn openDiskStat(io: *IO, file: *File) void {
            assert(file.state == .closed);
            const device_number = io.readDeviceNumber("/dev/triedb") orelse return;
            comptime assert(std.fmt.count(
                disk_stat_path_format,
                .{ std.math.maxInt(u32), std.math.maxInt(u32) },
            ) < sysfs_path_size_max);
            var path_buffer: [sysfs_path_size_max]u8 = undefined;
            // The assert above shows that the path and its zero fit.
            const path = std.mem.printSentinel(&path_buffer, disk_stat_path_format, .{
                device_number.major,
                device_number.minor,
            }, 0) catch unreachable;
            file.open(io, path);
        }

        /// This reads each online CPU's placeholders and opens its `scaling_cur_freq`.
        /// Every CPU stays `null` for the run unless the driver is `amd-pstate-epp`.
        /// A CPU that is offline at startup stays `null` for the run.
        fn openCpuFrequencies(sampler: *Sampler, io: *IO) void {
            var path_buffer: [sysfs_path_size_max]u8 = undefined;
            // A longer name has another byte where this one has its newline.
            var driver_buffer: [cpu_frequency_driver.len]u8 = undefined;
            // CPU 0 stays online on the supported hosts (`arch_cpu_is_hotpluggable`).
            // So the sampler reads the driver name there.
            const driver_path = formatCpufreqPath(&path_buffer, 0, "scaling_driver");
            const driver = readFile(io, driver_path, &driver_buffer) orelse return;
            if (!std.mem.eql(u8, driver, cpu_frequency_driver)) return;
            // No queued read uses the buffer of `/proc/stat` during startup.
            assert(sampler.getFile(.proc_stat).state != .reading);
            const proc_stat_text =
                readFile(io, "/proc/stat", &sampler.proc_stat_buffer) orelse return;
            const proc_stat = cpu.parseProcStat(proc_stat_text) orelse return;
            for (
                proc_stat.cpu_time_ticks_busy,
                &sampler.frequency_placeholders,
                sampler.getFiles(.cpu_frequency),
                0..,
            ) |time_ticks_busy, *placeholders, *file, cpu_number| {
                assert(file.state == .closed);
                // Only an online CPU has a `cpuN` line (`show_stat` in `fs/proc/stat.c`).
                if (time_ticks_busy == null) continue;
                const scaling_min_freq =
                    readMinFrequency(io, cpu_number, "scaling_min_freq") orelse continue;
                const cpuinfo_min_freq =
                    readMinFrequency(io, cpu_number, "cpuinfo_min_freq") orelse continue;
                placeholders.* = .{
                    .scaling_min_freq = scaling_min_freq,
                    .cpuinfo_min_freq = cpuinfo_min_freq,
                };
                file.open(io, formatCpufreqPath(&path_buffer, cpu_number, "scaling_cur_freq"));
            }
        }

        /// This reads one minimum frequency of a CPU in kHz, or returns `null` when it cannot.
        fn readMinFrequency(io: *IO, cpu_number: usize, comptime name: []const u8) ?u32 {
            var path_buffer: [sysfs_path_size_max]u8 = undefined;
            var buffer: [cpu_frequency_size_max]u8 = undefined;
            const path = formatCpufreqPath(&path_buffer, cpu_number, name);
            return cpu.parseFrequency(readFile(io, path, &buffer) orelse return null);
        }

        /// This finds the interface of the default route, then opens `/proc/net/dev`.
        /// The route is read only here, so a route or name that changes later needs a restart.
        fn openNetDev(sampler: *Sampler, io: *IO) void {
            const file = sampler.getFile(.net_dev);
            assert(file.state == .closed);
            assert(sampler.interface_name == null);
            var route_buffer: [network.route_size_max]u8 = undefined;
            const route_text = readFile(io, "/proc/net/route", &route_buffer) orelse return;
            // A full buffer may hold a cut file, which may hide a lower-metric default route.
            if (route_text.len == route_buffer.len) return;
            const route_interface_name = network.parseRoute(route_text) orelse return;
            assert(route_interface_name.len <= network.interface_name_size_max);
            const interface_name = sampler.interface_name_buffer[0..route_interface_name.len];
            @memcpy(interface_name, route_interface_name);
            sampler.interface_name = interface_name;
            file.open(io, "/proc/net/dev");
        }

        /// This reads a file once at startup, or returns `null` when it cannot.
        fn readFile(io: *IO, path: [:0]const u8, buffer: []u8) ?[]const u8 {
            const fd = io.open(path) orelse return null;
            defer io.close(fd);
            const size = io.read(fd, buffer) orelse return null;
            return buffer[0..size];
        }

        /// This closes every open file, except an inotify instance whose read runs.
        /// Linux cancels that read when it tears down the ring (`io_uring/io_uring.c`).
        /// The caller must take every other completion first.
        /// A pending read can still write its buffer.
        /// This is only for the tests.
        /// The program exits without it.
        pub fn deinit(sampler: *Sampler, io: *IO) void {
            for (&sampler.files) |*file| {
                assert(file.state != .reading);
                if (file.state == .idle) file.close(io);
            }
            if (sampler.cgroup_inotify.state == .idle) sampler.cgroup_inotify.close(io);
        }

        /// This queues this tick's reads.
        /// A closed instance gets a new watch, then a scan.
        /// The watch comes first to see a unit that starts during the scan.
        /// The scan gives each unit all its open tries.
        /// The inotify read goes in the same submit as the file reads.
        pub fn queue(sampler: *Sampler, io: *IO) void {
            if (sampler.cgroup_inotify.state == .closed) {
                if (io.openInotify(cgroup_system_slice_path)) |fd| {
                    sampler.cgroup_inotify.state = .{ .idle = .{ .fd = fd, .size = null } };
                }
                sampler.cgroup_open_try_counts_remaining = .initFill(cgroup_open_try_count_max);
            }
            sampler.openCgroupFiles(io);
            for (&sampler.files, 0..) |*file, index| {
                file.queue(io, .{
                    .operation = .file_read,
                    // The index is below `file_count_max`, so it fits a `u16`.
                    .slot = @intCast(index),
                    .generation = sampler.tick,
                });
            }
            sampler.cgroup_inotify.queue(io, .{ .operation = .inotify_read });
        }

        /// This opens the files of each unit that has tries left and no open file.
        /// A unit with a read still running on one file waits for its completion.
        fn openCgroupFiles(sampler: *Sampler, io: *IO) void {
            for (std.enums.values(Unit)) |unit| {
                const try_count_remaining = sampler.cgroup_open_try_counts_remaining.getPtr(unit);
                if (try_count_remaining.* == 0) continue;
                const files = sampler.getFilesForUnit(unit);
                if (countFilesClosed(files) < files.len) continue;
                try_count_remaining.* -= 1;
                for (files, cgroup_paths.get(unit), 0..) |*file, path, opened_count| {
                    file.open(io, path);
                    if (file.state != .closed) continue;
                    for (files[0..opened_count]) |*opened| opened.close(io);
                    break;
                } else {
                    // Open files need no more tries.
                    try_count_remaining.* = 0;
                }
                const closed_count = countFilesClosed(files);
                assert(closed_count == 0 or closed_count == files.len);
            }
        }

        fn countFilesClosed(files: *const [CgroupFileKind.count]File) u32 {
            var count: u32 = 0;
            for (files) |file| count += @intFromBool(file.state == .closed);
            return count;
        }

        /// This takes the completion of a read.
        pub fn complete(sampler: *Sampler, io: *IO, completion: Completion) void {
            switch (completion.user_data.operation) {
                .file_read => sampler.completeFile(io, completion),
                .inotify_read => sampler.completeInotify(io, completion),
                // The sampler queues no socket operation.
                .socket => unreachable,
            }
        }

        /// This takes the completion of a file read.
        /// A failed unit read closes the unit's idle files.
        /// It also gives the unit one open try.
        /// A file still reading closes when its read completes.
        fn completeFile(sampler: *Sampler, io: *IO, completion: Completion) void {
            const slot = completion.user_data.slot;
            assert(slot < file_count_max);
            sampler.files[slot].complete(.{
                .result = completion.result,
                .is_current = completion.user_data.generation == sampler.tick,
            });
            const slot_first = comptime FileKind.cgroup.calculateSlotFirst();
            if (slot < slot_first) return;
            const unit = std.enums.values(Unit)[(slot - slot_first) / CgroupFileKind.count];
            const files = sampler.getFilesForUnit(unit);
            if (completion.result > 0 and countFilesClosed(files) == 0) return;
            for (files) |*file| {
                if (file.state == .idle) file.close(io);
            }
            const try_count_remaining = sampler.cgroup_open_try_counts_remaining.getPtr(unit);
            try_count_remaining.* = @max(try_count_remaining.*, 1);
        }

        /// This takes the completion of the inotify read.
        /// Each created unit gets all its open tries.
        /// An error, an event without a name, or bad bytes close the instance.
        /// Then the next deadline watches again and scans every unit.
        fn completeInotify(sampler: *Sampler, io: *IO, completion: Completion) void {
            assert(completion.user_data.slot == 0);
            // An event that arrives in a later tick still counts.
            sampler.cgroup_inotify.complete(.{ .result = completion.result, .is_current = true });
            const events: service.UnitEvents = if (sampler.cgroup_inotify.takeText()) |text|
                service.parseUnitEvents(text)
            else
                .{ .units = .empty, .rescan = true };
            for (std.enums.values(Unit)) |unit| {
                if (events.units.contains(unit)) {
                    sampler.cgroup_open_try_counts_remaining.set(unit, cgroup_open_try_count_max);
                }
            }
            if (events.rescan) sampler.cgroup_inotify.close(io);
        }

        /// This parses this tick's reads and ends the tick.
        /// Each read gives its bytes to one sample only.
        /// A read that completes later gives no value.
        pub fn sample(sampler: *Sampler, time_ms: u64) Sample {
            const proc_stat_text = sampler.getFile(.proc_stat).takeText();
            const loadavg_text = sampler.getFile(.loadavg).takeText();
            const cpu_temperature_text = sampler.getFile(.cpu_temperature).takeText();
            const meminfo_text = sampler.getFile(.meminfo).takeText();
            const free_hugepages_2mib_text = sampler.getFile(.free_hugepages_2mib).takeText();
            const free_hugepages_1gib_text = sampler.getFile(.free_hugepages_1gib).takeText();
            const disk_stat_text = sampler.getFile(.disk_stat).takeText();
            const net_dev_text = sampler.getFile(.net_dev).takeText();
            var cpu_frequencies_khz: [cpu.cpu_count_max]?u32 = undefined;
            for (&cpu_frequencies_khz, sampler.getFiles(.cpu_frequency)) |*frequency_khz, *file| {
                frequency_khz.* = if (file.takeText()) |text| cpu.parseFrequency(text) else null;
            }
            var services: std.EnumArray(Unit, ?UnitReading) = undefined;
            for (&services.values, std.enums.values(Unit)) |*reading, unit| {
                reading.* = takeUnitReading(sampler.getFilesForUnit(unit));
            }
            sampler.tick +%= 1;
            return .{
                .time_ms = time_ms,
                .cpu_model = sampler.cpu_model,
                .frequency_placeholders = &sampler.frequency_placeholders,
                .proc_stat = if (proc_stat_text) |text| cpu.parseProcStat(text) else null,
                .thread_count = if (loadavg_text) |text| cpu.parseThreadCount(text) else null,
                .cpu_frequencies_khz = cpu_frequencies_khz,
                .cpu_temperature_millicelsius = if (cpu_temperature_text) |text|
                    cpu.parseTemperature(text)
                else
                    null,
                .meminfo = if (meminfo_text) |text| memory.parseMeminfo(text) else null,
                .hugepage_count_free_2mib = if (free_hugepages_2mib_text) |text|
                    stdx.parseDecimalLine(text)
                else
                    null,
                .hugepage_count_free_1gib = if (free_hugepages_1gib_text) |text|
                    stdx.parseDecimalLine(text)
                else
                    null,
                // A text needs an open file, which needs the interface (`openNetDev`).
                .link_stats = if (net_dev_text) |text| network.parseNetDev(.{
                    .text = text,
                    .interface_name = sampler.interface_name.?,
                }) else null,
                .disk_stat = if (disk_stat_text) |text| triedb.parseDiskStat(text) else null,
                .services = services,
            };
        }

        /// This returns a unit's reading from the last read of each of its files.
        /// It is `null` when a file is closed, as when the unit is not running.
        /// A field is `null` when its read is late.
        fn takeUnitReading(files: *[CgroupFileKind.count]File) ?UnitReading {
            // Each text is taken, even with no reading, so no text is left for the next tick.
            const cpu_stat_text = files[@backingInt(CgroupFileKind.cpu_stat)].takeText();
            const memory_stat_text = files[@backingInt(CgroupFileKind.memory_stat)].takeText();
            const pids_current_text = files[@backingInt(CgroupFileKind.pids_current)].takeText();
            if (countFilesClosed(files) > 0) return null;
            return .{
                .usage_usec = if (cpu_stat_text) |text| service.parseCpuStat(text) else null,
                .memory_stat = if (memory_stat_text) |text| service.parseMemoryStat(text) else null,
                .thread_count = if (pids_current_text) |text|
                    service.parseThreadCount(text)
                else
                    null,
            };
        }
    };
}
