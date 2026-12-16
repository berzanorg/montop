//! This reads the machine's files every tick and makes a `Sample` from them.
//! At startup it reads what it keeps for the run, like the CPU model and the route's interface.
//! It learns of started Monad services by inotify.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("constants.zig");
const cpu = @import("cpu.zig");
const memory = @import("memory.zig");
const network = @import("network.zig");
const service = @import("service.zig");
const stdx = @import("stdx.zig");
const triedb = @import("triedb.zig");
const Completion = @import("io.zig").Completion;
const Sample = @import("history.zig").Sample;
const Unit = service.Unit;
const UnitReading = @import("history.zig").UnitReading;
const UserData = @import("io.zig").UserData;

/// This is the longest CPU line of `/proc/stat`, with 10 numbers of 20 digits (`fs/proc/stat.c`).
pub const proc_stat_line_size_max = "cpu127".len + 10 * (" ".len + 20) + "\n".len;

/// This is the most bytes of `/proc/stat` that one read copies, enough to reach the `intr` line.
pub const proc_stat_size_max = 32 * stdx.KiB;

comptime {
    const size_max = (cpu.cpu_count_max + 1) * proc_stat_line_size_max + "intr ".len;
    assert(proc_stat_size_max == std.math.ceilPowerOfTwoAssert(usize, size_max));
}

/// This is the longest load, which Linux writes as `%lu.%02lu`.
/// Its whole part is 64 bits shifted right by 11 (`include/linux/sched/loadavg.h`).
/// Its fraction is at most 99 (`LOAD_FRAC` in the same file).
const load_longest = std.fmt.comptimePrint("{d}.99", .{std.math.maxInt(u64) >> 11});

/// This is the most bytes of `/proc/loadavg` that one read copies.
const loadavg_size_max = 128;

comptime {
    // Linux writes 3 loads, then `%u/%d %d` (`fs/proc/loadavg.c`).
    const unsigned = std.fmt.comptimePrint("{d}", .{std.math.maxInt(u32)});
    const signed = std.fmt.comptimePrint("{d}", .{std.math.minInt(i32)});
    const line = load_longest ++ " " ++ load_longest ++ " " ++ load_longest ++ " " ++
        unsigned ++ "/" ++ signed ++ " " ++ signed ++ "\n";
    assert(loadavg_size_max == std.math.ceilPowerOfTwoAssert(usize, line.len));
}

/// This is the most bytes of `/proc/pressure/cpu` that one read copies.
const cpu_pressure_size_max = 256;

comptime {
    // Linux writes a `some` line and a `full` line (`psi_show` in `kernel/sched/psi.c`).
    // Each has 3 averages written as loads, then a 64-bit total.
    const total = std.fmt.comptimePrint("{d}", .{std.math.maxInt(u64)});
    const line = "some avg10=" ++ load_longest ++ " avg60=" ++ load_longest ++ " avg300=" ++
        load_longest ++ " total=" ++ total ++ "\n";
    assert(cpu_pressure_size_max == std.math.ceilPowerOfTwoAssert(usize, 2 * line.len));
}

/// This is the most bytes of `/proc/meminfo` that one read copies.
const meminfo_size_max = 4 * stdx.KiB;

comptime {
    // On x86_64, Linux 6.17 writes the lines in `fs/proc/meminfo.c`, `mm/memtest.c`,
    // `mm/hugetlb.c` and `arch/x86/mm/pat/set_memory.c`.
    const line_count_max = 49 + 1 + 6 + 3;
    // No text before a number is longer than `HardwareCorrupted: `.
    const digit_count_max = std.fmt.count("{d}", .{std.math.maxInt(u64)});
    const size_max = line_count_max * ("HardwareCorrupted: ".len + digit_count_max + " kB\n".len);
    assert(meminfo_size_max == std.math.ceilPowerOfTwoAssert(usize, size_max));
}

/// This is the most bytes of a file with one 64-bit number that one read copies.
const number_size_max = 32;

comptime {
    // Linux writes a temperature with `%ld` (`drivers/hwmon/hwmon.c`).
    const temperature_line = std.fmt.comptimePrint("{d}\n", .{std.math.minInt(i64)});
    // Linux writes a free hugepage count with `%lu` (`mm/hugetlb.c`).
    const count_line = std.fmt.comptimePrint("{d}\n", .{std.math.maxInt(u64)});
    // Linux writes `pids.current` with `%lld` (`cgroup_seqfile_show` in `kernel/cgroup/cgroup.c`).
    const pids_current_line = std.fmt.comptimePrint("{d}\n", .{std.math.minInt(i64)});
    const line_size_max = @max(temperature_line.len, count_line.len, pids_current_line.len);
    assert(number_size_max == std.math.ceilPowerOfTwoAssert(usize, line_size_max));
}

/// This is the most bytes of a block device's `stat` that one read copies.
const disk_stat_size_max = 512;

comptime {
    // Linux writes 10 numbers of 64 bits and 7 of 32 bits (`block/genhd.c`).
    // The widest numbers are longer than their padding to 8 columns.
    const wide_digit_count_max = std.fmt.count("{d}", .{std.math.maxInt(u64)});
    const narrow_digit_count_max = std.fmt.count("{d}", .{std.math.maxInt(u32)});
    const line_size_max = 10 * wide_digit_count_max + 7 * narrow_digit_count_max +
        16 * " ".len + "\n".len;
    assert(disk_stat_size_max == std.math.ceilPowerOfTwoAssert(usize, line_size_max));
}

/// This is one page, as a read of `/proc/net/dev` gives whole lines up to a page (`fs/seq_file.c`).
/// An interface past the first page reads as `null`.
const net_dev_size_max = 4 * stdx.KiB;

const snmp_size_max = 32 * stdx.KiB;

comptime {
    // Linux writes each pair of `IcmpMsg:` lines in `icmpmsg_put_line` (`net/ipv4/proc.c`).
    const ICMPMSG_MIB_MAX = 512;
    const PERLINE = 16;
    const digit_count_max = std.fmt.count("{d}", .{std.math.maxInt(u64)});
    const icmp_msg_size_max = ICMPMSG_MIB_MAX * (" OutType255".len + " ".len + digit_count_max) +
        ICMPMSG_MIB_MAX / PERLINE * 2 * "\nIcmpMsg:".len;
    // The `Ip:`, `Icmp:`, `Tcp:`, `Udp:` and `UdpLite:` pairs take less than 3 KiB.
    const size_max = icmp_msg_size_max + 3 * stdx.KiB;
    assert(snmp_size_max == std.math.ceilPowerOfTwoAssert(usize, size_max));
}

/// This is a block device's `stat`, linked by its numbers (`device_add` in `drivers/base/core.c`).
const disk_stat_path_format = "/sys/dev/block/{d}:{d}/stat";

/// This is Zen 3's family, the lowest whose temperature the sampler reads.
/// Some older CPUs show Tctl with an offset (`tctl_offset_table` in `drivers/hwmon/k10temp.c`).
const cpu_family_min = 0x19;

/// This is the Tctl of AMD node 0, whose PCI slot is 0x18 (`arch/x86/kernel/amd_node.c`).
/// Linux binds one k10temp device to each node (`k10temp_probe` in `drivers/hwmon/k10temp.c`).
/// The path exists only while k10temp is bound to the device (`drivers/base/dd.c`).
const cpu_temperature_path_format =
    "/sys/bus/pci/drivers/k10temp/0000:00:18.3/hwmon/hwmon{d}/temp1_input";

/// This is AMD node 1's k10temp device, whose presence makes the temperature `null`.
/// Node 0's Tctl then covers only part of the machine.
const k10temp_node_1_path = "/sys/bus/pci/drivers/k10temp/0000:00:19.3";

/// This is the number of hwmon devices tried at startup, one `open` each.
/// Linux gives the lowest free number, so `hwmon128` needs 128 others (`drivers/hwmon/hwmon.c`).
pub const hwmon_count_max = 128;

/// This is the most bytes of a path that the sampler makes, with its final zero.
const sysfs_path_size_max = 128;

comptime {
    const path = std.fmt.comptimePrint(cpu_temperature_path_format, .{hwmon_count_max - 1});
    assert(sysfs_path_size_max == std.math.ceilPowerOfTwoAssert(usize, path.len + 1));
}

/// This is the most bytes of a cpufreq file that one read copies.
const cpu_frequency_size_max = 16;

comptime {
    // Linux writes a frequency with `%u` (`drivers/cpufreq/cpufreq.c`).
    const line = std.fmt.comptimePrint("{d}\n", .{std.math.maxInt(u32)});
    assert(cpu_frequency_size_max == std.math.ceilPowerOfTwoAssert(usize, line.len));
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

/// This is the default folder of a service's cgroup (`man 5 systemd.resource-control`).
/// No Monad unit sets another with `Slice=` (`debian/usr/lib/systemd/system/` in monad-bft).
pub const cgroup_system_slice_path = "/sys/fs/cgroup/system.slice";

/// This names each cgroup file read for each unit, in slot order.
pub const CgroupFileKind = enum {
    cpu_stat,
    memory_stat,
    pids_current,
    cpuset_cpus,

    pub const count = std.enums.values(CgroupFileKind).len;

    /// The last kind is optional, as the cpuset controller may be off (`kernel/cgroup/cgroup.c`).
    pub const required_count = count - 1;

    comptime {
        assert(@backingInt(CgroupFileKind.cpuset_cpus) == required_count);
    }

    pub fn name(file: CgroupFileKind) [:0]const u8 {
        return switch (file) {
            .cpu_stat => "cpu.stat",
            .memory_stat => "memory.stat",
            .pids_current => "pids.current",
            .cpuset_cpus => "cpuset.cpus",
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

/// A unit gets one try per tick for 1 s to open its files.
/// A controller turned on after the folder is made adds its files later (`kernel/cgroup/cgroup.c`).
pub const cgroup_open_try_count_max = @divExact(std.time.ms_per_s, constants.tick_ms);

/// This is the most bytes of a unit's `cpu.stat` that one read copies.
const cgroup_cpu_stat_size_max = 512;

comptime {
    // Linux 6.8 to 6.17 writes at most 5 lines in `kernel/cgroup/rstat.c`.
    // It writes at most 5 more in `kernel/sched/core.c`.
    const line_count_max = 5 + 5;
    const digit_count_max = std.fmt.count("{d}", .{std.math.maxInt(u64)});
    const size_max = line_count_max * ("core_sched.force_idle_usec ".len + digit_count_max + 1);
    assert(cgroup_cpu_stat_size_max == std.math.ceilPowerOfTwoAssert(usize, size_max));
}

/// This is the size of the one buffer Linux writes a unit's `memory.stat` into (`mm/memcontrol.c`).
pub const cgroup_memory_stat_size_max = 4 * stdx.KiB;

pub const cgroup_cpuset_cpus_size_max = 512;

comptime {
    // Linux writes each CPU at most once, with a comma, a dash or the newline after it.
    const cpu_number_size_max = std.fmt.count("{d}", .{cpu.cpu_count_max - 1});
    const size_max = cpu.cpu_count_max * (cpu_number_size_max + 1);
    assert(cgroup_cpuset_cpus_size_max == std.math.ceilPowerOfTwoAssert(usize, size_max));
}

/// This names each kind of file in `Sampler.files`, whose slots follow this order.
const FileKind = enum {
    proc_stat,
    loadavg,
    cpu_temperature,
    cpu_pressure,
    meminfo,
    free_hugepages_2mib,
    free_hugepages_1gib,
    disk_stat,
    net_dev,
    snmp,
    /// CPU n's `scaling_cur_freq` is file n of this kind.
    cpu_frequency,
    /// Each unit has its `CgroupFileKind` files side by side, in unit order.
    cgroup,

    fn count(kind: FileKind) u32 {
        return switch (kind) {
            .proc_stat,
            .loadavg,
            .cpu_temperature,
            .cpu_pressure,
            .meminfo,
            .free_hugepages_2mib,
            .free_hugepages_1gib,
            .disk_stat,
            .net_dev,
            .snmp,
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

const file_count_max = constants.file_count_max;

comptime {
    var file_count: u32 = 0;
    for (std.enums.values(FileKind)) |kind| file_count += kind.count();
    assert(file_count == file_count_max);
    assert(file_count_max <= std.math.maxInt(@FieldType(UserData, "slot")));
    // The cgroup files come last, as `completeFile` expects.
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
            /// This keeps an idle file's last read size until `sample` takes it, `null` for none.
            state: union(enum) {
                closed,
                idle: struct { fd: i32, size: ?u32 },
                reading: i32,
            },
            buffer: []u8,

            comptime {
                assert(@sizeOf(File) == 32);
            }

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

            /// This takes the result of the file's read, which gives no value if failed or late.
            fn complete(file: *File, options: struct { result: i32, is_current: bool }) void {
                assert(file.state == .reading);
                const fd = file.state.reading;
                // A negative result is an errno, so `cast` gives `null`.
                const size = if (options.is_current) std.math.cast(u32, options.result) else null;
                if (size) |value| assert(value <= file.buffer.len);
                file.state = .{ .idle = .{ .fd = fd, .size = size } };
            }

            /// This returns the bytes of the last read once.
            /// The parser judges a full buffer, which may hold a cut file.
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

            /// This returns the parsed bytes of the last read once.
            fn takeValue(
                file: *File,
                comptime parse: anytype,
            ) @typeInfo(@TypeOf(parse)).@"fn".return_type.? {
                return parse(file.takeText() orelse return null);
            }
        };

        files: [file_count_max]File,
        proc_stat_buffer: [proc_stat_size_max]u8,
        loadavg_buffer: [loadavg_size_max]u8,
        cpu_temperature_buffer: [number_size_max]u8,
        cpu_pressure_buffer: [cpu_pressure_size_max]u8,
        meminfo_buffer: [meminfo_size_max]u8,
        free_hugepages_2mib_buffer: [number_size_max]u8,
        free_hugepages_1gib_buffer: [number_size_max]u8,
        disk_stat_buffer: [disk_stat_size_max]u8,
        net_dev_buffer: [net_dev_size_max]u8,
        snmp_buffer: [snmp_size_max]u8,
        cpu_frequency_buffers: [cpu.cpu_count_max][cpu_frequency_size_max]u8,
        cgroup_cpu_stat_buffers: [service.service_count][cgroup_cpu_stat_size_max]u8,
        cgroup_memory_stat_buffers: [service.service_count][cgroup_memory_stat_size_max]u8,
        cgroup_pids_current_buffers: [service.service_count][number_size_max]u8,
        cgroup_cpuset_cpus_buffers: [service.service_count][cgroup_cpuset_cpus_size_max]u8,
        /// This is the inotify instance on `system.slice`, with its read.
        /// A failure closes it until the next deadline.
        cgroup_inotify: File,
        cgroup_inotify_buffer: [service.event_buffer_size]u8,
        /// This counts the deadlines left to open each unit's files.
        cgroup_open_try_counts_remaining: std.EnumArray(Unit, u32),
        /// This is the default route's interface at startup, in `interface_name_buffer`.
        interface_name: ?[]const u8,
        interface_name_buffer: [network.interface_name_size_max]u8,
        /// This points into `cpu_model_buffer`.
        cpu_model: ?[]const u8,
        cpu_model_buffer: [cpu.brand_size_max]u8,
        frequency_placeholders: [cpu.cpu_count_max]?cpu.FrequencyPlaceholders,
        /// This is the `generation` of this tick's reads.
        tick: u32,

        comptime {
            assert(@sizeOf(Sampler) == 160928);
        }

        /// This fills the sampler in place, as file buffers, names and samples point into it.
        pub fn init(sampler: *Sampler, io: *IO) void {
            sampler.* = .{
                .files = undefined,
                .proc_stat_buffer = undefined,
                .loadavg_buffer = undefined,
                .cpu_temperature_buffer = undefined,
                .cpu_pressure_buffer = undefined,
                .meminfo_buffer = undefined,
                .free_hugepages_2mib_buffer = undefined,
                .free_hugepages_1gib_buffer = undefined,
                .disk_stat_buffer = undefined,
                .net_dev_buffer = undefined,
                .snmp_buffer = undefined,
                .cpu_frequency_buffers = undefined,
                .cgroup_cpu_stat_buffers = undefined,
                .cgroup_memory_stat_buffers = undefined,
                .cgroup_pids_current_buffers = undefined,
                .cgroup_cpuset_cpus_buffers = undefined,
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
                        .cpu_pressure => &sampler.cpu_pressure_buffer,
                        .meminfo => &sampler.meminfo_buffer,
                        .free_hugepages_2mib => &sampler.free_hugepages_2mib_buffer,
                        .free_hugepages_1gib => &sampler.free_hugepages_1gib_buffer,
                        .disk_stat => &sampler.disk_stat_buffer,
                        .net_dev => &sampler.net_dev_buffer,
                        .snmp => &sampler.snmp_buffer,
                        .cpu_frequency => &sampler.cpu_frequency_buffers[index],
                        .cgroup => buffer: {
                            const cgroup_files = comptime std.enums.values(CgroupFileKind);
                            const unit_index = index / CgroupFileKind.count;
                            break :buffer switch (cgroup_files[index % CgroupFileKind.count]) {
                                .cpu_stat => &sampler.cgroup_cpu_stat_buffers[unit_index],
                                .memory_stat => &sampler.cgroup_memory_stat_buffers[unit_index],
                                .pids_current => &sampler.cgroup_pids_current_buffers[unit_index],
                                .cpuset_cpus => &sampler.cgroup_cpuset_cpus_buffers[unit_index],
                            };
                        },
                    };
                    file.* = .{ .state = .closed, .buffer = buffer };
                }
            }
            sampler.openFiles(io);
        }

        /// This opens each file outside the cgroups, leaving one that fails closed for the run.
        fn openFiles(sampler: *Sampler, io: *IO) void {
            sampler.getFile(.proc_stat).open(io, "/proc/stat");
            sampler.getFile(.loadavg).open(io, "/proc/loadavg");
            openCpuTemperature(io, sampler.getFile(.cpu_temperature));
            // Linux makes the file only when PSI is on (`psi_proc_init` in `kernel/sched/psi.c`).
            // Its mode 0666 lets any user read it.
            sampler.getFile(.cpu_pressure).open(io, "/proc/pressure/cpu");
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
            sampler.getFile(.snmp).open(io, "/proc/net/snmp");
            sampler.openCpuFrequencies(io);
        }

        /// This returns the file of a kind with one file.
        fn getFile(sampler: *Sampler, comptime kind: FileKind) *File {
            comptime assert(kind.count() == 1);
            return &sampler.files[comptime kind.calculateSlotFirst()];
        }

        /// This returns the files of a kind with more than one file.
        fn getFiles(sampler: *Sampler, comptime kind: FileKind) *[kind.count()]File {
            comptime assert(kind.count() > 1);
            return sampler.files[comptime kind.calculateSlotFirst()..][0..comptime kind.count()];
        }

        /// This returns the files of a unit, in the order of `CgroupFileKind`.
        fn getFilesForUnit(sampler: *Sampler, unit: Unit) *[CgroupFileKind.count]File {
            return sampler.files[calculateSlotFirstForUnit(unit)..][0..CgroupFileKind.count];
        }

        /// This returns the slot of the unit's first file, its `cpu.stat`.
        pub fn calculateSlotFirstForUnit(unit: Unit) usize {
            const slot_first = comptime FileKind.cgroup.calculateSlotFirst();
            const offset = @as(usize, @backingInt(unit)) * CgroupFileKind.count;
            return slot_first + offset;
        }

        /// This reads the CPU model from the brand as Linux does (`arch/x86/kernel/cpu/common.c`).
        /// It is `null` without an AMD model, as on a CPU that is not x86_64.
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

        /// This reads the CPU family from CPUID leaf 1 as Linux does (`arch/x86/lib/cpu.c`).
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
                // The assert after `sysfs_path_size_max` shows that the path and its zero fit.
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
        /// A CPU stays `null` for the run if offline at startup or without `amd-pstate-epp`.
        fn openCpuFrequencies(sampler: *Sampler, io: *IO) void {
            var path_buffer: [sysfs_path_size_max]u8 = undefined;
            // A longer name has another byte where this one has its newline.
            var driver_buffer: [cpu_frequency_driver.len]u8 = undefined;
            // The driver is read from CPU 0, as it stays online (`arch/x86/kernel/setup.c`).
            const driver_path = formatCpufreqPath(&path_buffer, 0, "scaling_driver");
            const driver = readFile(io, driver_path, &driver_buffer) orelse return;
            if (!std.mem.eql(u8, driver, cpu_frequency_driver)) return;
            // Startup borrows the buffer of `/proc/stat`, as no read is queued yet.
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
            // Default routes come first (`net/ipv4/fib_trie.c`), so a cut read still has them.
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
        /// The caller takes every other completion first, as a pending read writes its buffer.
        /// Only the tests and the simulator call it, as the program exits without it.
        pub fn deinit(sampler: *Sampler, io: *IO) void {
            for (&sampler.files) |*file| {
                assert(file.state != .reading);
                if (file.state == .idle) file.close(io);
            }
            if (sampler.cgroup_inotify.state == .idle) sampler.cgroup_inotify.close(io);
        }

        /// This queues this tick's reads.
        /// A closed instance gets a new watch first, so it sees a unit that starts during the scan.
        /// The scan gives each unit all its tries, as its open files may be from before a restart.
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
                    // The index is below `file_count_max`, so it fits a slot.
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
                    if (opened_count == CgroupFileKind.required_count) continue;
                    for (files[0..opened_count]) |*opened| opened.close(io);
                    break;
                } else {
                    // Open files need no more tries.
                    try_count_remaining.* = 0;
                }
                const closed_count_required =
                    countFilesClosed(files[0..CgroupFileKind.required_count]);
                assert(closed_count_required == 0 or countFilesClosed(files) == files.len);
            }
        }

        fn countFilesClosed(files: []const File) u32 {
            var count: u32 = 0;
            for (files) |file| count += @intFromBool(file.state == .closed);
            return count;
        }

        /// This takes the completion of a read.
        pub fn complete(sampler: *Sampler, io: *IO, completion: Completion) void {
            switch (completion.user_data.operation) {
                .file_read => sampler.completeFile(io, completion),
                .inotify_read => sampler.completeInotify(io, completion),
                // The sampler queues only file reads and inotify reads.
                .signalfd_read, .terminal_read, .socket, .line_write, .frame_write => unreachable,
            }
        }

        /// This takes the completion of a file read.
        /// A failed required read closes the unit's idle files to reopen with at least one try.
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
            const kind_index = (slot - slot_first) % CgroupFileKind.count;
            const kind = std.enums.values(CgroupFileKind)[kind_index];
            if (completion.result <= 0 and kind == .cpuset_cpus) {
                sampler.files[slot].close(io);
                return;
            }
            const files = sampler.getFilesForUnit(unit);
            const closed_count_required =
                countFilesClosed(files[0..CgroupFileKind.required_count]);
            if (completion.result > 0 and closed_count_required == 0) return;
            for (files) |*file| {
                if (file.state == .idle) file.close(io);
            }
            const try_count_remaining = sampler.cgroup_open_try_counts_remaining.getPtr(unit);
            try_count_remaining.* = @max(try_count_remaining.*, 1);
        }

        /// This takes the completion of the inotify read, giving each created unit all its tries.
        /// An error or an event without a name closes the instance, so the next deadline rescans.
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

        /// This parses this tick's reads and ends the tick, so a later read gives no value.
        pub fn sample(sampler: *Sampler, time_ms: u64) Sample {
            const net_dev_text = sampler.getFile(.net_dev).takeText();
            var cpu_frequencies_khz: [cpu.cpu_count_max]?u32 = undefined;
            for (&cpu_frequencies_khz, sampler.getFiles(.cpu_frequency)) |*frequency_khz, *file| {
                frequency_khz.* = file.takeValue(cpu.parseFrequency);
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
                .proc_stat = sampler.getFile(.proc_stat).takeValue(cpu.parseProcStat),
                .thread_count = sampler.getFile(.loadavg).takeValue(cpu.parseLoadavg),
                .cpu_frequencies_khz = cpu_frequencies_khz,
                .cpu_temperature_millicelsius = sampler.getFile(.cpu_temperature)
                    .takeValue(cpu.parseTemperature),
                .cpu_pressure_stall_us = sampler.getFile(.cpu_pressure)
                    .takeValue(cpu.parsePressure),
                .meminfo = sampler.getFile(.meminfo).takeValue(memory.parseMeminfo),
                .hugepage_count_free_2mib = sampler.getFile(.free_hugepages_2mib)
                    .takeValue(stdx.parseDecimalLine),
                .hugepage_count_free_1gib = sampler.getFile(.free_hugepages_1gib)
                    .takeValue(stdx.parseDecimalLine),
                .interface_name = sampler.interface_name,
                // A text needs an open file, which needs the interface (`openNetDev`).
                .link_stats = if (net_dev_text) |text| network.parseNetDev(.{
                    .text = text,
                    .interface_name = sampler.interface_name.?,
                }) else null,
                .udp_in_error_count = sampler.getFile(.snmp).takeValue(network.parseSnmp),
                .disk_stat = sampler.getFile(.disk_stat).takeValue(triedb.parseDiskStat),
                .services = services,
            };
        }

        /// This returns a unit's reading from the last read of each of its files.
        /// It is `null` when a required file is closed, as when the unit is not running.
        /// A field is `null` when its read is late.
        fn takeUnitReading(files: *[CgroupFileKind.count]File) ?UnitReading {
            // Each text is taken, even with no reading, so no text is left for the next tick.
            const reading: UnitReading = .{
                .usage_usec = files[@backingInt(CgroupFileKind.cpu_stat)]
                    .takeValue(service.parseCpuStat),
                .memory_stat = files[@backingInt(CgroupFileKind.memory_stat)]
                    .takeValue(service.parseMemoryStat),
                .thread_count = files[@backingInt(CgroupFileKind.pids_current)]
                    .takeValue(service.parsePidsCurrent),
                .pin_count = files[@backingInt(CgroupFileKind.cpuset_cpus)]
                    .takeValue(service.parseCpusetCpus),
            };
            if (countFilesClosed(files[0..CgroupFileKind.required_count]) > 0) return null;
            return reading;
        }
    };
}
