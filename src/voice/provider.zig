//! Optional providers are installed by the user, never named by a Ghost.
const std = @import("std");
const builtin = @import("builtin");
const Bytes = []const u8;
pub const Library = @import("../platform/library.zig");

pub fn open(a: std.mem.Allocator, exe: Bytes, comptime soname: Bytes, comptime dll: Bytes) !Library {
    switch (builtin.os.tag) {
        .windows => {
            const path = try std.fs.path.joinZ(a, &.{ std.fs.path.dirname(exe) orelse return error.NoVoiceProvider, dll });
            defer a.free(path);
            return Library.open(a, path);
        },
        .linux => {
            const multiarch = switch (builtin.cpu.arch) {
                .x86_64 => "/usr/lib/x86_64-linux-gnu/",
                .aarch64 => "/usr/lib/aarch64-linux-gnu/",
                .x86 => "/usr/lib/i386-linux-gnu/",
                else => "",
            };
            for ([_][:0]const u8{ multiarch ++ soname, "/usr/lib64/" ++ soname, "/usr/lib/" ++ soname, "/usr/local/lib/" ++ soname }) |path| {
                if (path[0] == '/') return Library.open(a, path) catch continue;
            }
            return error.NoVoiceProvider;
        },
        else => return error.NoVoiceProvider,
    }
}

pub fn bind(lib: Library, comptime Api: type, comptime prefix: Bytes) !Api {
    var api: Api = undefined;
    inline for (comptime std.meta.fieldNames(Api)) |name| {
        @field(api, name) = lib.lookup(@FieldType(Api, name), prefix ++ name) orelse return error.NoVoiceProvider;
    }
    return api;
}
