const std = @import("std");
const b = @import("../balloon.zig");
const sm = @import("../surface/model.zig");
const png = @import("../surface/png.zig");
const t = std.testing;
const io = t.io;

fn fixture(a: std.mem.Allocator, dir: std.Io.Dir, path: []const u8, w: u32, h: u32, color: sm.Pixel) !void {
    const bitmap = try sm.Bitmap.init(a, w, h);
    @memset(bitmap.pixels, color);
    try dir.writeFile(io, .{ .sub_path = path, .data = try png.encode(a, bitmap) });
}

const blue = sm.Pixel{ .r = 0, .g = 0, .b = 255, .a = 255 };
const red = sm.Pixel{ .r = 255, .g = 0, .b = 0, .a = 255 };

test "Balloon partner fallback uses the actual image's own settings and companion mask" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "DeScRiPt.txt", .data = "charset,Shift_JIS\nname,\x82\xa0\npaint_transparent_region_black,0\norigin.x,22\n" });
    try fixture(a, tmp.dir, "BaLlOoNk1.PNG", 100, 60, blue);
    try fixture(a, tmp.dir, "balloonk1.PNA", 100, 60, .{ .r = 111, .g = 111, .b = 111, .a = 255 });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloonk1s.txt", .data = "origin.y,27\nuse_self_alpha,1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloonp2def1s.txt", .data = "origin.y,38\n" });
    const result = try b.render(io, a, path, 1, .{ .scope = 2 });
    try t.expectEqualStrings("balloonk1.png", result.asset);
    try t.expectEqual(22, result.geometry.origin.x);
    try t.expectEqual(27, result.geometry.origin.y);
    try t.expectEqual(111, result.canvas.bitmap.at(30, 40).a);
    try t.expectEqual(255, result.canvas.bitmap.at(30, 40).b);
    try t.expectError(error.BalloonNotFound, b.render(io, a, path, 0, .{}));
}

test "Balloon sidecar marker aliases are clipped at the background edge, not wrapped" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\narrow0.x,-1\narrow0.y,4\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloons0s.txt", .data = "arrow.filename,icon\n" });
    try fixture(a, tmp.dir, "balloons0.png", 60, 45, blue);
    try fixture(a, tmp.dir, "icon0.png", 4, 3, red);
    const result = try b.render(io, a, path, 0, .{ .up = true });
    const image = result.canvas.bitmap;
    try t.expectEqual(red, image.at(59, 4).*);
    try t.expectEqual(blue, image.at(58, 4).*);
    try t.expectEqual(blue, image.at(0, 5).*);
    try t.expectEqual(blue, image.at(59, 7).*);
}

test "Balloon validation rejects invalid UTF-8 and impossible UI states before loading fonts" {
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try t.expectError(error.InvalidUtf8, b.render(io, a, "", 0, .{ .text = "\xc0" }));
    try t.expectError(error.InvalidSelection, b.render(io, a, "", 0, .{ .selected = 1, .labels = &.{.{ .text = "only" }} }));
    try t.expectError(error.InvalidBalloonInput, b.render(io, a, "", 6, .{ .input = true }));
    try t.expectError(error.InvalidFontHeight, b.render(io, a, "", 0, .{ .font_height = 0 }));
}

test "input area remains horizontal, uses its own fill and honors c5 fallback" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data =
        \\use_self_alpha,1
        \\vertical,1
        \\communicatebox.background.color.r,255
        \\communicatebox.background.color.g,0
        \\communicatebox.background.color.b,0
        \\communicatebox.x,10
        \\communicatebox.y,20
        \\communicatebox.width,50
        \\communicatebox.height,20
    });
    try fixture(a, tmp.dir, "balloonc0.png", 120, 60, blue);
    try fixture(a, tmp.dir, "balloons0.png", 150, 96, blue);
    const input = try b.render(io, a, path, 0, .{ .input = true });
    try t.expectEqual(red, input.canvas.bitmap.at(10, 20).*);
    try t.expectEqual(blue, input.canvas.bitmap.at(60, 20).*);
    const fallback = try b.render(io, a, path, 5, .{ .input = true });
    try t.expectEqualStrings("balloons0.png", fallback.asset);
    try t.expectEqual(fallback.geometry.valid, fallback.geometry.box);
    try fixture(a, tmp.dir, "surface0.png", 20, 84, red);
    const combined = try b.beside(io, a, a, fallback, path, 0);
    try t.expectEqual(-150, combined.x);
    try t.expectEqual(170, combined.bitmap.width);
}
