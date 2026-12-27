const std = @import("std");
const lang = @import("../i18n.zig");
const wx = @import("../ui/wx.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

test "a headless chooser cannot silently use the first prefix" {
    if (std.c.getenv("DISPLAY") != null or std.c.getenv("WAYLAND_DISPLAY") != null) return error.SkipZigTest;
    try std.testing.expectError(error.DialogUnavailable, choose(std.testing.allocator, &.{ "/a", "/b" }, "Example", false));
}

test "a path cannot inject extra lines, bidi overrides or invalid UTF-8 into a row" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const label = try displayPath(a, &buf, "/<b>测试</b>\n\x1b\x00\xff\u{202e}\\x0a");
    try std.testing.expectEqualStrings("/<b>测试</b>\\x0a\\x1b\\x00\\xff\\xe2\\x80\\xae\\x5cx0a", label);
    try std.testing.expectEqualStrings("/a\\xe2\\x80\\x8bb", try displayPath(a, &buf, "/a\u{200b}b"));
    try std.testing.expectEqualStrings("/a\\x5cxff", try displayPath(a, &buf, "/a\\xff"));
    try std.testing.expectEqualStrings("/a\\xff", try displayPath(a, &buf, "/a\xff"));
}

test "prefix labels keep the distinguishing suffix of long literal UTF-8 paths" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const component = "/测试/ab";
    const repeated: [128][component.len]u8 = @splat(component.*);
    const root = std.mem.asBytes(&repeated);
    const path = try std.fmt.allocPrint(a, "{s}/_A&B <1>", .{root});
    defer a.free(path);
    try std.testing.expectEqualStrings(path, try displayPath(a, &buf, path));
}

// Linux filenames are byte strings. Keep ordinary text (including markup)
// literal, and give unsafe bytes distinct, reversible labels.
pub fn displayPath(a: Allocator, out: *std.ArrayList(u8), path: Bytes) ![:0]const u8 {
    out.clearRetainingCapacity();
    var start: usize = 0;
    var i: usize = 0;
    while (i < path.len) {
        const n = std.unicode.utf8ByteSequenceLength(path[i]) catch 0;
        const cp = if (n != 0 and n <= path.len - i) std.unicode.utf8Decode(path[i..][0..n]) catch null else null;
        const end = i + if (cp != null) n else 1;
        switch (cp orelse 0) {
            0...31, '\\', 127...159, 0xad, 0x61c, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff => {
                try out.appendSlice(a, path[start..i]);
                for (path[i..end]) |byte| try out.print(a, "\\x{x:0>2}", .{byte});
                start = end;
            },
            else => {},
        }
        i = end;
    }
    try out.appendSlice(a, path[start..]);
    try out.append(a, 0);
    return out.items[0 .. out.items.len - 1 :0];
}

pub const Choice = struct { index: usize, global: bool };

/// The unchecked choice is private to the Ghost whose engine is starting.
pub fn choose(a: Allocator, paths: []const []const u8, name: Bytes, missing: bool) !?Choice {
    if (paths.len == 0) return null;
    const api = try wx.get();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const labels = try scratch.alloc([*:0]const u8, paths.len);
    for (paths, labels) |path, *label| {
        var buf: std.ArrayList(u8) = .empty;
        label.* = (try displayPath(scratch, &buf, path)).ptr;
    }
    var global: c_int = 0;
    const heading = try scratch.printSentinel("{s} — {s}", .{ lang.text(if (missing) .wine_missing else .wine_heading), name }, 0);
    const result = api.prefix.?(
        lang.text(.wine_title).ptr,
        heading.ptr,
        lang.text(.cancel).ptr,
        lang.text(.ok).ptr,
        @ptrCast(labels.ptr),
        labels.len,
        lang.text(.wine_global_label).ptr,
        &global,
    );
    if (result == -1) return null;
    if (result < 0 or result >= paths.len) return error.DialogUnavailable;
    return .{ .index = @intCast(result), .global = global != 0 };
}
