const std = @import("std");
const sys = @import("system.zig");
const Io = std.Io;
const Bytes = []const u8;
const eql = std.mem.eql;

extern "c" fn get_nprocs() c_int;

const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int,
    yday: c_int,
    isdst: c_int,
    gmtoff: c_long,
    zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(*const std.c.time_t, *Tm) ?*Tm;

pub fn localTime(ms: i64) !Tm {
    const seconds: std.c.time_t = @intCast(@divFloor(ms, std.time.ms_per_s));
    var tm: Tm = undefined;
    _ = localtime_r(&seconds, &tm) orelse return error.LocalTimeUnavailable;
    return tm;
}

pub fn zone(io: Io) sys.Zone {
    const tm = localTime(Io.Clock.real.now(io).toMilliseconds()) catch return .{};
    return .{ .east_minutes = @intCast(@divTrunc(tm.gmtoff, 60)), .dst = if (tm.isdst < 0) null else tm.isdst > 0 };
}

// One bounded read, including on machines with thousands of per-core rows.
// Keep complete lines only; procfs and sysfs publish newline-terminated data.
fn prefix(io: Io, path: Bytes, buf: []u8) Bytes {
    const file = Io.Dir.openFileAbsolute(io, path, .{}) catch return "";
    defer file.close(io);
    const n = file.readStreaming(io, &.{buf}) catch return "";
    const last = std.mem.findScalarLast(u8, buf[0..n], '\n') orelse return "";
    return buf[0 .. last + 1];
}

fn first(text: Bytes, key: Bytes, separator: u8) Bytes {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const end = std.mem.findScalar(u8, line, separator) orelse continue;
        if (eql(u8, std.mem.trimEnd(u8, line[0..end], " \t"), key))
            return std.mem.trim(u8, line[end + 1 ..], " \t");
    }
    return "";
}

fn parseCpu(m: *sys.Machine, text: Bytes) void {
    m.vendor.set(first(text, "vendor_id", ':'));
    if (m.vendor.len == 0) m.vendor.set(first(text, "CPU implementer", ':'));
    m.cpu_name.set(first(text, "model name", ':'));
    if (m.cpu_name.len == 0) m.cpu_name.set(first(text, "Processor", ':'));
    if (m.cpu_name.len == 0) m.cpu_name.set(first(text, "uarch", ':'));
    const mhz = std.mem.sliceTo(first(text, "cpu MHz", ':'), '.');
    m.clock = std.fmt.parseUnsigned(u32, mhz, 10) catch null;
    var flags = first(text, "flags", ':');
    if (flags.len == 0) flags = first(text, "Features", ':');
    var tokens = std.mem.tokenizeAny(u8, flags, " \t");
    while (tokens.next()) |token| {
        var word: [64]u8 = undefined;
        if (token.len > word.len or std.mem.findNone(u8, token, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-") != null) continue;
        m.features.word(if (eql(u8, token, "pni")) "SSE3" else std.ascii.upperString(&word, token));
    }
}

pub fn identify(io: Io, m: *sys.Machine) void {
    var buf: [8192]u8 = undefined;
    m.version.set(prefix(io, "/proc/sys/kernel/osrelease", &buf));
    var parts = std.mem.tokenizeAny(u8, prefix(io, "/proc/sys/kernel/version", &buf), " \t\n");
    while (parts.next()) |part| {
        if (part[0] != '#') continue;
        m.build.set(std.mem.sliceTo(part[1..], '-'));
        break;
    }
    for ([_]Bytes{ "/etc/os-release", "/usr/lib/os-release" }) |file| {
        const pretty = first(prefix(io, file, &buf), "PRETTY_NAME", '=');
        if (pretty.len == 0) continue;
        m.name.set(std.mem.trim(u8, pretty, "\"'"));
        break;
    }
    if (m.name.len == 0) {
        m.name.set("Linux");
        m.name.word(m.version.slice());
    }
    const count = get_nprocs();
    if (count > 0) m.count = @intCast(count);
    parseCpu(m, prefix(io, "/proc/cpuinfo", &buf));
    if (m.clock == null) {
        const khz = std.mem.sliceTo(prefix(io, "/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq", &buf), '\n');
        if (std.fmt.parseUnsigned(u32, khz, 10)) |frequency| m.clock = frequency / 1000 else |_| {}
    }
}

fn parseTicks(text: Bytes) ?sys.Ticks {
    const end = std.mem.findScalar(u8, text, '\n') orelse return null;
    var fields = std.mem.tokenizeAny(u8, text[0..end], " \t");
    if (!eql(u8, fields.next() orelse return null, "cpu")) return null;
    var ticks: sys.Ticks = .{ .total = 0, .idle = 0 };
    // Guest times are already charged to user/nice. Idle includes iowait.
    for (0..8) |i| {
        const value = std.fmt.parseUnsigned(u64, fields.next() orelse return null, 10) catch return null;
        ticks.total = std.math.add(u64, ticks.total, value) catch return null;
        if (i == 3 or i == 4) ticks.idle += value;
    }
    return ticks;
}

fn kb(text: Bytes, key: Bytes) ?u64 {
    const raw = first(text, key, ':');
    if (!std.mem.endsWith(u8, raw, " kB")) return null;
    return std.fmt.parseUnsigned(u64, raw[0 .. raw.len - 3], 10) catch null;
}

fn parseMemory(text: Bytes) sys.Memory {
    const total = kb(text, "MemTotal") orelse return .{};
    const available = kb(text, "MemAvailable") orelse kb(text, "MemFree");
    return .{
        .total_kb = total,
        .available_kb = if (available != null and available.? <= total) available else null,
        .virtual_kb = if (kb(text, "SwapTotal")) |swap| std.math.add(u64, total, swap) catch null else null,
    };
}

pub fn read(io: Io) sys.Reading {
    var buf: [4096]u8 = undefined;
    const ticks = parseTicks(prefix(io, "/proc/stat", buf[0..512]));
    return .{ .ticks = ticks, .memory = parseMemory(prefix(io, "/proc/meminfo", &buf)) };
}

test "system samples count idle IO once, exclude guest ticks and reject partial lines" {
    try std.testing.expectEqualDeep(@as(?sys.Ticks, .{ .total = 100, .idle = 65 }), parseTicks("cpu  10 2 20 60 5 1 1 1 7 1\ncpu0 1 2 3 4\n"));
    try std.testing.expectEqual(null, parseTicks("cpu 1 2 3\n"));
    try std.testing.expectEqual(null, parseTicks("cpu 1 2 3 4 5 6 7 8"));
    try std.testing.expectEqualDeep(sys.Memory{ .total_kb = 8192, .available_kb = 3072, .virtual_kb = 9216 }, parseMemory("MemTotal: 8192 kB\nMemFree: 32 kB\nMemAvailable: 3072 kB\nSwapTotal: 1024 kB\n"));
    try std.testing.expectEqualDeep(sys.Memory{ .total_kb = 100 }, parseMemory("MemTotal: 100 kB\nMemAvailable: 200 kB\nSwapTotal: 4 MB\n"));
    var machine: sys.Machine = .{};
    parseCpu(&machine, "vendor_id\t: GenuineIntel\nmodel name: Example CPU\ncpu MHz : 2500.031\nflags: mmx sse sse2 pni\n\nmodel name: other\n");
    try std.testing.expectEqualStrings("Example CPU", machine.cpu_name.slice());
    try std.testing.expectEqualStrings("MMX SSE SSE2 SSE3", machine.features.slice());
    try std.testing.expectEqual(2500, machine.clock.?);
}
