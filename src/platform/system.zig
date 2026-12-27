//! Owned, bounded host information. Missing measurements are not zeroes.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
pub const native = if (windows) @import("system_windows.zig") else @import("system_linux.zig");
pub const os_type = if (windows) "Windows" else "Linux";

pub fn uptimeMs(io: std.Io) u64 {
    if (windows) return @import("win32.zig").GetTickCount64();
    return @intCast(@max(0, std.Io.Clock.boot.now(io).toMilliseconds()));
}

fn Text(comptime capacity: usize) type {
    return struct {
        data: [capacity]u8 = undefined,
        len: usize = 0,

        pub fn slice(self: *const @This()) []const u8 {
            return self.data[0..self.len];
        }

        pub fn set(self: *@This(), raw: []const u8) void {
            const value = std.mem.trim(u8, raw, " \t\r\n");
            if (value.len > capacity or std.mem.findAny(u8, value, "\r\n\x00") != null or !std.unicode.utf8ValidateSlice(value)) return;
            @memcpy(self.data[0..value.len], value);
            self.len = value.len;
        }

        pub fn word(self: *@This(), value: []const u8) void {
            if (value.len == 0 or value.len + 1 > capacity - self.len) return;
            if (self.len != 0) {
                self.data[self.len] = ' ';
                self.len += 1;
            }
            @memcpy(self.data[self.len..][0..value.len], value);
            self.len += value.len;
        }
    };
}

pub const Machine = struct {
    name: Text(256) = .{},
    version: Text(128) = .{},
    build: Text(64) = .{},
    parent_type: []const u8 = "",
    parent_name: Text(256) = .{},
    count: ?u32 = null,
    vendor: Text(128) = .{},
    cpu_name: Text(256) = .{},
    clock: ?u32 = null,
    features: Text(2048) = .{},
};

pub const Zone = struct {
    east_minutes: ?i32 = null,
    dst: ?bool = null,
};

pub const Ticks = struct { total: u64, idle: u64 };
pub const Memory = struct {
    total_kb: ?u64 = null,
    available_kb: ?u64 = null,
    virtual_kb: ?u64 = null,
};
pub const Reading = struct { ticks: ?Ticks = null, memory: Memory = .{} };
