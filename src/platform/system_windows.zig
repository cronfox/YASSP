const std = @import("std");
const sys = @import("system.zig");
const Io = std.Io;
const Bytes = []const u8;
const Wide = [*:0]const u16;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Handle = std.os.windows.HANDLE;

const TimeZoneInformation = extern struct {
    bias: i32,
    standard_name: [32]u16,
    standard_date: [8]u16,
    standard_bias: i32,
    daylight_name: [32]u16,
    daylight_date: [8]u16,
    daylight_bias: i32,
};
extern "kernel32" fn GetTimeZoneInformation(*TimeZoneInformation) callconv(.winapi) u32;

pub fn zone(_: Io) sys.Zone {
    var tz: TimeZoneInformation = undefined;
    const state = GetTimeZoneInformation(&tz);
    const adjustment = switch (state) {
        0 => 0,
        1 => tz.standard_bias,
        2 => tz.daylight_bias,
        else => return .{},
    };
    return .{ .east_minutes = -(tz.bias + adjustment), .dst = state == 2 };
}

const Version = extern struct {
    size: u32 = @sizeOf(Version),
    major: u32 = 0,
    minor: u32 = 0,
    build: u32 = 0,
    platform: u32 = 0,
    service_pack: [128]u16 = @splat(0),
};
extern "ntdll" fn RtlGetVersion(*Version) callconv(.winapi) i32;
extern "kernel32" fn GetModuleHandleW(?Wide) callconv(.winapi) ?Handle;
extern "kernel32" fn GetProcAddress(Handle, [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetActiveProcessorCount(u16) callconv(.winapi) u32;
extern "kernel32" fn IsProcessorFeaturePresent(u32) callconv(.winapi) i32;
extern "advapi32" fn RegGetValueW(usize, Wide, Wide, u32, ?*u32, *anyopaque, *u32) callconv(.winapi) i32;
const hklm: usize = @bitCast(@as(isize, -2147483646));
const current_version = wide("SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion");
const processor = wide("HARDWARE\\DESCRIPTION\\System\\CentralProcessor\\0");

fn text(path: Wide, key: Wide, buf: *[768]u8) Bytes {
    var value: [256]u16 = undefined;
    var size: u32 = @sizeOf(@TypeOf(value));
    if (RegGetValueW(hklm, path, key, 2, null, &value, &size) != 0) return "";
    const units = std.mem.sliceTo(value[0 .. size / 2], 0);
    const n = std.unicode.utf16LeToUtf8(buf, units) catch return "";
    return buf[0..n];
}

fn parent(m: *sys.Machine) void {
    if (std.mem.startsWith(u8, m.name.slice(), "ReactOS")) {
        m.parent_type = "ReactOS";
        m.parent_name.set(m.name.slice());
        return;
    }
    const module = GetModuleHandleW(wide("ntdll.dll")) orelse return;
    if (GetProcAddress(module, "wine_get_version") == null) return;
    m.parent_type = "Wine";
    const proc = GetProcAddress(module, "wine_get_host_version") orelse return;
    const host: *const fn (*?[*:0]const u8, *?[*:0]const u8) callconv(.c) void = @ptrCast(@alignCast(proc));
    var name: ?[*:0]const u8 = null;
    var version: ?[*:0]const u8 = null;
    host(&name, &version);
    var buf: [256]u8 = undefined;
    m.parent_name.set(std.fmt.bufPrint(&buf, "{s} {s}", .{ std.mem.span(name orelse return), std.mem.span(version orelse "") }) catch return);
}

pub fn identify(_: Io, m: *sys.Machine) void {
    var version: Version = .{};
    var buf: [768]u8 = undefined;
    if (RtlGetVersion(&version) == 0) {
        m.version.set(std.fmt.bufPrint(&buf, "{d}.{d}", .{ version.major, version.minor }) catch unreachable);
        m.build.set(std.fmt.bufPrint(&buf, "{d}", .{version.build}) catch unreachable);
    }
    const product = text(current_version, wide("ProductName"), &buf);
    // Windows 11 still advertises the Windows 10 product name in this key.
    if (version.build >= 22000 and std.mem.startsWith(u8, product, "Windows 10")) {
        m.name.set("Windows 11");
    } else m.name.set(if (product.len == 0) "Windows" else product);
    const display = text(current_version, wide("DisplayVersion"), &buf);
    if (std.mem.findAny(u8, display, "\r\n") == null) m.name.word(display);
    parent(m);
    const count = GetActiveProcessorCount(0xffff);
    if (count != 0) m.count = count;
    m.vendor.set(text(processor, wide("VendorIdentifier"), &buf));
    m.cpu_name.set(text(processor, wide("ProcessorNameString"), &buf));
    if (m.cpu_name.len == 0) m.cpu_name.set(text(processor, wide("Identifier"), &buf));
    var mhz: u32 = undefined;
    var size: u32 = @sizeOf(u32);
    if (RegGetValueW(hklm, processor, wide("~MHz"), 0x10, null, &mhz, &size) == 0) m.clock = mhz;
    // PF_*_INSTRUCTIONS_AVAILABLE identifiers, checked at runtime rather
    // than reporting the instruction set used to build YASSP.
    for ([_]u32{ 3, 6, 10, 13, 36, 37, 38, 39, 40, 41, 19, 30, 31 }, [_]Bytes{ "MMX", "SSE", "SSE2", "SSE3", "SSSE3", "SSE4.1", "SSE4.2", "AVX", "AVX2", "AVX512F", "NEON", "ARMV8_CRYPTO", "CRC32" }) |id, label| {
        if (IsProcessorFeaturePresent(id) != 0) m.features.word(label);
    }
}

const MemoryStatus = extern struct {
    length: u32,
    load: u32,
    total: u64,
    available: u64,
    page_file: u64,
    available_page_file: u64,
    virtual: u64,
    available_virtual: u64,
    extended: u64,
};
extern "kernel32" fn GlobalMemoryStatusEx(*MemoryStatus) callconv(.winapi) i32;
extern "kernel32" fn GetSystemTimes(*u64, *u64, *u64) callconv(.winapi) i32;

pub fn read(_: Io) sys.Reading {
    var result: sys.Reading = .{};
    var idle: u64 = undefined;
    var kernel: u64 = undefined;
    var user: u64 = undefined;
    // Kernel time already includes idle time.
    if (GetSystemTimes(&idle, &kernel, &user) != 0) result.ticks = .{ .total = kernel + user, .idle = idle };
    var memory: MemoryStatus = undefined;
    memory.length = @sizeOf(MemoryStatus);
    if (GlobalMemoryStatusEx(&memory) != 0) result.memory = .{
        .total_kb = memory.total / 1024,
        .available_kb = memory.available / 1024,
        .virtual_kb = memory.virtual / 1024,
    };
    return result;
}
