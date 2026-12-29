//! The Shell owns both the aggregate and the destructive confirmation. Never
//! enumerate individual recycle items or suppress the Shell's own UI.
const Snapshot = @import("../desktop/recycle_bin.zig").Snapshot;
const Info = extern struct {
    size: u32 = @sizeOf(Info),
    bytes: i64 align(if (@sizeOf(usize) == 4) 1 else 8) = -1,
    count: i64 align(if (@sizeOf(usize) == 4) 1 else 8) = -1,
};

extern "shell32" fn SHQueryRecycleBinW(?[*:0]const u16, *Info) callconv(.winapi) i32;
extern "shell32" fn SHEmptyRecycleBinW(?*anyopaque, ?[*:0]const u16, u32) callconv(.winapi) i32;
extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;

pub fn snapshot() ?Snapshot {
    if (@import("builtin").is_test or CoInitializeEx(null, 2) < 0) return null;
    defer CoUninitialize();
    var info = Info{};
    if (SHQueryRecycleBinW(null, &info) != 0 or info.count < 0 or info.bytes < 0) return null;
    return .{ .count = @intCast(info.count), .bytes = @intCast(info.bytes) };
}

pub fn askShell() bool {
    if (@import("builtin").is_test or CoInitializeEx(null, 2) < 0) return false;
    defer CoUninitialize();
    // Flags 0: leave confirmation, progress and cancellation to Windows.
    return SHEmptyRecycleBinW(null, null, 0) == 0;
}
