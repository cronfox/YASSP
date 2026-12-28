//! Select one numbered series, never interleave a fallback series on gaps.
const std = @import("std");
const names = @import("names.zig");
const Fields = @import("model.zig").Fields;
const Loader = @import("../surface.zig").Loader;
const Bytes = []const u8;
const Frame = @This();

path: Bytes,
after_ms: ?u32,

test "Balloon online loops a scoped sparse sequence numerically with sidecar interval and fallback" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "Art");
    for ([_]Bytes{ "online0.png", "online1.png", "onlinek0.png", "onlinep8def0.png", "onlinep8def2.png", "onlinep8def10.png", "Art/a0.png", "Art/a1.png", "Art/a1.pna" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    var loader = try Loader.open(io, a, try tmp.dir.realPathFileAlloc(io, ".", a));
    defer loader.close();
    try testing.expectEqualStrings("online1.png", (try select(&loader, &.{}, 2, 500)).?.path);
    try testing.expectEqual(null, (try select(&loader, &.{}, 1, 500)).?.after_ms);
    try testing.expectEqualStrings("onlinep8def2.png", (try select(&loader, &.{}, 8, 900)).?.path);
    try testing.expectEqualStrings("onlinep8def10.png", (try select(&loader, &.{}, 8, 1050)).?.path);
    try testing.expectEqualStrings("onlinep8def0.png", (try select(&loader, &.{}, 8, 1500)).?.path);
    const fields = try @import("descriptor.zig").parse(a, "onlinemarker.interval,600", "onlinemarker.filename,art/a\nonlinemarker.interval,2");
    const selected = (try select(&loader, &fields, 8, 71)).?;
    try testing.expectEqualStrings("art/a1.png", selected.path);
    try testing.expectEqual(29, selected.after_ms.?);
}

pub fn select(loader: *Loader, fields: *const Fields, scope: u32, elapsed: u64) !?Frame {
    const interval = @max(50, std.fmt.parseUnsigned(u32, fields.get("onlinemarker.interval") orelse "500", 10) catch 500);
    for (try names.parts(loader.arena, fields, scope, .online, 0)) |first| {
        const entries = loader.siblings(first) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        const file = std.fs.path.basenameWindows(first);
        const stem = file[0 .. file.len - "0.png".len];
        var numbers: std.ArrayList(u32) = .empty;
        for (entries) |entry| {
            if (entry.kind != .file and entry.kind != .unknown) continue;
            const name = entry.name;
            if (name.len <= stem.len + 4 or !std.ascii.startsWithIgnoreCase(name, stem) or !std.ascii.endsWithIgnoreCase(name, ".png")) continue;
            const n = names.bodyNumber(name[stem.len .. name.len - 4]) orelse continue;
            try numbers.append(loader.arena, n);
        }
        if (numbers.items.len == 0) continue;
        std.mem.sortUnstable(u32, numbers.items, {}, std.sort.asc(u32));
        var count: usize = 1;
        for (numbers.items[1..]) |n| {
            if (n == numbers.items[count - 1]) continue;
            numbers.items[count] = n;
            count += 1;
        }
        const frame = numbers.items[(elapsed / interval) % count];
        return .{
            .path = if (frame == 0) first else try loader.arena.print("{s}{d}.png", .{ first[0 .. first.len - "0.png".len], frame }),
            .after_ms = if (count > 1) interval - @as(u32, @intCast(elapsed % interval)) else null,
        };
    }
    return null;
}
