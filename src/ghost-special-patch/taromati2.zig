const std = @import("std");
const Bytes = []const u8;

pub const uuids = [_]*const [24]u8{
    "R5dVNluBvKjtQqjP0dAuoA==", // Published .ukagaka/ metainfo URL
    "wmsqJe9zhfqNux4euCyXSg==", // stable-mirror homeurl without metainfo
};

// Taromati2 package-factory release 47755548778, file.dic, GHOST.INgit.
// No upstream dictionary text is distributed with this rule.
pub const git_walk: @import("root.zig").Rule = .{
    .heading = "GHOST.INgit{",
    .sha256 = "33798f42ca2758dce16cfc31d7da254884cba47f3d590de5527c549525284dfe",
    .insert = guard,
};

/// Wine clamps Z:\.. to Z:\. Starting at '.', each '/..' adds three ASCII
/// characters. Check the drive root once, retaining the original Git test.
pub fn guard(a: std.mem.Allocator, text: Bytes, start: usize, depth: usize) std.mem.Allocator.Error!Bytes {
    const marker = "\twhile ";
    const at = (std.mem.findPos(u8, text, start, marker) orelse unreachable) + marker.len;
    return a.print("{s}STRLEN(_dir)<={d} && {s}", .{ text[0..at], 1 + 3 * depth, text[at..] });
}
