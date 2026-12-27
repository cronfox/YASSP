//! Load a specific library chosen by the caller. Never search the current
//! working directory for a DLL or one of its dependencies.
const std = @import("std");
const builtin = @import("builtin");
const Library = @This();
const Handle = *anyopaque;
const windows = builtin.os.tag == .windows;

handle: Handle,

pub fn open(a: std.mem.Allocator, path: [:0]const u8) !Library {
    std.debug.assert(std.fs.path.isAbsolute(path));
    const handle = switch (builtin.os.tag) {
        .windows => blk: {
            const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, path);
            defer a.free(wide);
            const search_dll_load_dir = 0x100;
            const search_default_dirs = 0x1000;
            break :blk LoadLibraryExW(wide.ptr, null, search_dll_load_dir | search_default_dirs);
        },
        .linux => std.c.dlopen(path.ptr, .{ .NOW = true }),
        else => return error.UnsupportedPlatform,
    };
    return .{ .handle = handle orelse return error.ModuleOpenFailed };
}

pub fn lookup(self: Library, comptime T: type, name: [*:0]const u8) ?T {
    const symbol = if (windows) GetProcAddress(self.handle, name) else @call(.never_tail, std.c.dlsym, .{ self.handle, name });
    return @ptrCast(@alignCast(symbol));
}

pub fn close(self: Library) void {
    self.unload() catch {};
}

pub fn unload(self: Library) !void {
    const ok = if (windows) FreeLibrary(self.handle) != 0 else std.c.dlclose(self.handle) == 0;
    if (!ok) return error.LibraryUnloadFailed;
}

extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?Handle, u32) callconv(.winapi) ?Handle;
extern "kernel32" fn FreeLibrary(Handle) callconv(.winapi) c_int;
extern "kernel32" fn GetProcAddress(Handle, [*:0]const u8) callconv(.winapi) ?*anyopaque;
