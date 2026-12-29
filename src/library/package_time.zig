//! Read the opened package itself, never a path from a selector or usage history.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const windows = std.os.windows;

extern "kernel32" fn GetFileTime(windows.HANDLE, *windows.FILETIME, ?*windows.FILETIME, ?*windows.FILETIME) callconv(.winapi) i32;

pub fn linuxStat(dir: Io.Dir, mask: linux.STATX, st: *linux.Statx) bool {
    return linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, mask, st) == 0;
}

pub fn windowsCreation(dir: Io.Dir) ?Io.Timestamp {
    var creation: windows.FILETIME = undefined;
    if (GetFileTime(dir.handle, &creation, null, null) == 0) return null;
    const ticks = @as(u64, creation.dwHighDateTime) << 32 | creation.dwLowDateTime;
    if (ticks == 0 or ticks > std.math.maxInt(i64)) return null;
    return windows.fromSysTime(@intCast(ticks));
}

// Explorer can sort on ctime as an approximation. It is not an installation
// record: a rename or permissions change must not reset install_time.
pub fn created(dir: Io.Dir) ?i64 {
    switch (@import("builtin").os.tag) {
        .linux => {
            var st: linux.Statx = undefined;
            if (linuxStat(dir, .{ .BTIME = true }, &st) and st.mask.BTIME) return st.btime.sec;
        },
        .windows => return (windowsCreation(dir) orelse return null).toSeconds(),
        else => {},
    }
    return null;
}
