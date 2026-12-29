//! Main-thread handoff only. The supervisor has resolved and rechecked the
//! exact target shown in the consent view. No command line comes from a talk.
const std = @import("std");
const wx = @import("wx.zig");
const action = @import("../desktop/action.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

fn z(a: Allocator, value: Bytes) ![*:0]const u8 {
    if (value.len == 0 or std.mem.findScalar(u8, value, 0) != null) return error.InvalidText;
    return (try a.dupeSentinel(u8, value, 0)).ptr;
}

pub fn launch(a: Allocator, target: action.Target, exe: Bytes, profile: Bytes, name: Bytes) !void {
    const api: *const wx.c.YasspExplorerApi = (try wx.get()).explorer;
    const value = try z(a, target.value);
    if (target.mode == .shortcut) {
        const paths = [_][*:0]const u8{value};
        if (api.shortcut.?(try z(a, exe), try z(a, profile), try z(a, name), &paths, 1, 0) != 1) return error.ShortcutFailed;
    } else if (api.open.?(value, @backingInt(target.mode)) != 1) return error.OpenFailed;
}
