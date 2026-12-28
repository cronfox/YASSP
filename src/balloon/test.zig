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

test "Balloon alpha uses the actual pNdef and input PNG's grayscale PNA, not a fallback's" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    // Truecolor and 8-bit grayscale PNGs, 48 x 32. Each row repeats
    // (30,40,50), (60,70,80), (30,40,50) and mask values 255, 0, 91.
    var rgb_buf: [128]u8 = undefined;
    const rgb = try std.fmt.hexToBytes(&rgb_buf, "89504e470d0a1a0a0000000d4948445200000030000000200802000000dbb66c4b" ++
        "0000003a4944415478daedcea11100200c00b14e528d4657a3d97f9a760a0e11f3f732916bd7b9d34f2680808080808080808080808080808080805e4e03b813842e3018c6ac0000000049454e44ae426082");
    var gray_buf: [96]u8 = undefined;
    const gray = try std.fmt.hexToBytes(&gray_buf, "89504e470d0a1a0a0000000d494844520000003000000020080000000071bfa4c0" ++
        "0000001c4944415478da63f8cf104d126218d530aa6154c3a886510d234103000a67b41f34e86fb90000000049454e44ae426082");
    try tmp.dir.writeFile(io, .{ .sub_path = "BalloonP12DEF0.PnG", .data = rgb });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloonC3.PNG", .data = rgb });
    try tmp.dir.writeFile(io, .{ .sub_path = "BALLOONc3.pNA", .data = gray });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloonc3s.txt", .data = "use_input_alpha,1\npaint_transparent_region_black,1\n" });
    try fixture(a, tmp.dir, "balloonk0.png", 48, 32, red);
    try fixture(a, tmp.dir, "balloonk0.pna", 48, 32, .{ .r = 17, .g = 17, .b = 17, .a = 255 });
    for ([_][]const u8{ "0", "1", "true", "full" }, [_]u8{ 0, 0, 0, 255 }) |mode, key_alpha| {
        try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = try a.print("use_self_alpha,{s}\n", .{mode}) });
        const body = (try b.render(io, a, path, 0, .{ .scope = 12 })).canvas.bitmap;
        try t.expectEqual(key_alpha, body.at(0, 0).a);
        try t.expectEqual(sm.Pixel{ .r = 60, .g = 70, .b = 80, .a = 255 }, body.at(1, 0).*);
        try t.expectEqual(key_alpha, body.at(2, 0).a);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "balloonp12def0.PNA", .data = gray });
    for ([_]struct { []const u8, u8 }{
        .{ "use_self_alpha,0", 0 },
        .{ "use_self_alpha,1", 30 },
        .{ "use_self_alpha,true\npaint_transparent_region_black,1", 0 },
        .{ "use_self_alpha,full", 30 },
    }) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = case[0] });
        const body = (try b.render(io, a, path, 0, .{ .scope = 12 })).canvas.bitmap;
        try t.expectEqual(255, body.at(0, 0).a);
        try t.expectEqual(0, body.at(1, 0).a);
        try t.expectEqual(91, body.at(2, 0).a);
        try t.expectEqual(case[1], body.at(2, 0).r);
    }
    const input_fields = "use_self_alpha,1\nvalidrect.bottom,16\n" ++
        "communicatebox.x,10\ncommunicatebox.y,8\ncommunicatebox.width,24\ncommunicatebox.height,12\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = input_fields });
    const binary = (try b.render(io, a, path, 3, .{ .input = true })).canvas.bitmap;
    try t.expectEqual(0, binary.at(1, 0).a);
    try t.expectEqual(255, binary.at(2, 0).a);
    const textarea = (try b.render(io, a, path, 5, .{ .scope = 12, .input = true })).canvas.bitmap;
    try t.expectEqual(0, textarea.at(1, 31).a);
    try t.expectEqual(255, textarea.at(2, 31).a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = input_fields ++ "use_input_alpha,1\n" });
    const translucent = (try b.render(io, a, path, 3, .{ .input = true })).canvas.bitmap;
    try t.expectEqual(sm.Pixel{ .r = 30, .g = 40, .b = 50, .a = 91 }, translucent.at(2, 0).*);
    try t.expectEqual(255, translucent.at(20, 12).a);
}

test "Balloon alpha honors explicit black paint without replacing embedded transparency" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bg = try sm.Bitmap.init(a, 48, 32);
    @memset(bg.pixels, blue);
    bg.pixels[0].a = 64;
    bg.pixels[1] = red;
    try tmp.dir.writeFile(io, .{ .sub_path = "balloons0.png", .data = try png.encode(a, bg) });
    try fixture(a, tmp.dir, "balloons0.pna", 48, 32, .{ .r = 17, .g = 17, .b = 17, .a = 255 });
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,true\n" });
    const unpainted = (try b.render(io, a, path, 0, .{})).canvas.bitmap;
    try t.expectEqualSlices(sm.Pixel, bg.pixels, unpainted.pixels);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,full\npaint_transparent_region_black,1\n" });
    const painted = (try b.render(io, a, path, 0, .{})).canvas.bitmap;
    try t.expectEqual(sm.Pixel{ .r = 0, .g = 0, .b = 0, .a = 64 }, painted.pixels[0]);
    try t.expectEqual(red, painted.pixels[1]);
    try t.expectEqual(sm.Pixel{ .r = 0, .g = 0, .b = 0, .a = 255 }, painted.pixels[2]);
}

test "Balloon alpha clips online artwork at transparent and translucent edges unless enabled globally" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bg = try sm.Bitmap.init(a, 48, 32);
    @memset(bg.pixels, blue);
    bg.pixels[0].a = 0;
    bg.pixels[1].a = 91;
    try tmp.dir.writeFile(io, .{ .sub_path = "balloons0.png", .data = try png.encode(a, bg) });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloons0s.txt", .data = "overlay_outside_balloon,1\n" });
    try fixture(a, tmp.dir, "OnLine0.PNG", 3, 1, red);
    const fields = "use_self_alpha,1\nonlinemarker.x,0\nonlinemarker.y,0\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = fields });
    const clipped = (try b.render(io, a, path, 0, .{ .online = 0 })).canvas.bitmap;
    try t.expectEqual(0, clipped.pixels[0].a);
    try t.expectEqual(sm.Pixel{ .r = 255, .g = 0, .b = 0, .a = 91 }, clipped.pixels[1]);
    try t.expectEqual(red, clipped.pixels[2]);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = fields ++ "overlay_outside_balloon,1\n" });
    const outside = (try b.render(io, a, path, 0, .{ .online = 0 })).canvas.bitmap;
    try t.expectEqualSlices(sm.Pixel, &.{ red, red, red, blue }, outside.pixels[0..4]);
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

test "Balloon automatic placement isolates a malformed sidecar on the unused image" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloons1s.txt", .data = "marker.filename,../outside\n" });
    try fixture(a, tmp.dir, "balloons0.png", 50, 40, blue);
    try fixture(a, tmp.dir, "balloons1.png", 50, 40, red);
    const shown = try b.renderFacing(io, a, path, 0, &.{}, .{}, .{ .right = null, .automatic = true });
    try t.expectEqualStrings("balloons0.png", shown.asset);
    try t.expectError(error.UnsafeBalloonPath, b.render(io, a, path, 1, .{}));
    const other = try b.renderFacing(io, a, path, 1, &.{}, .{}, .{ .right = false, .automatic = true });
    try t.expectEqualStrings("balloons0.png", other.asset);
}

test "Balloon automatic placement ignores an unusable opposite PNG without accepting it as a primary" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\n" });
    try fixture(a, tmp.dir, "balloons0.png", 50, 40, blue);
    try tmp.dir.createDir(io, "balloons1.png", .default_dir);
    for ([_]?bool{ null, false, true }) |right| {
        const side: b.Facing = .{ .right = right, .automatic = true };
        const shown = try b.renderFacing(io, a, path, 0, &.{}, .{}, side);
        try t.expectEqualStrings("balloons0.png", shown.asset);
        try t.expectEqual(0, (try b.describeBody(io, a, path, 0, 0, &.{}, side)).id);
    }
    try t.expectError(error.UnsafeShellPath, b.render(io, a, path, 1, .{}));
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
