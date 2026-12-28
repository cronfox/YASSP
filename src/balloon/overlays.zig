//! Decorations use base-image coordinates even when their pixels enlarge
//! the native window. Keep the original alpha separate from text and links.
const std = @import("std");
const m = @import("model.zig");
const sm = @import("../surface/model.zig");
const paint = @import("paint.zig");
const Overlays = @This();
const Item = struct { image: sm.Bitmap, point: m.Point };

outside: bool,
items: [6]Item = undefined,
len: usize = 0,

test "Balloon overlay bounds retain a signed origin and cannot borrow opacity from text" {
    const testing = std.testing;
    var base: [6]sm.Pixel = @splat(.{ .r = 100, .g = 10, .b = 5, .a = 255 });
    base[1].a = 0;
    var ink: [4]sm.Pixel = @splat(.{ .r = 1, .g = 255, .b = 1, .a = 255 });
    const image = sm.Bitmap{ .width = 2, .height = 2, .pixels = &ink };
    const body = sm.Bitmap{ .width = 3, .height = 2, .pixels = &base };
    var parts = Overlays{ .outside = false };
    const alpha = try parts.silhouette(testing.allocator, body);
    defer testing.allocator.free(alpha);
    base[1].a = 255;
    _ = parts.add(image, .{ .x = 0, .y = 0 });
    const masked = try parts.finish(testing.allocator, body, alpha);
    try testing.expectEqual(255, masked.bitmap.at(0, 0).g);
    try testing.expectEqual(10, masked.bitmap.at(1, 0).g);
    parts = .{ .outside = true };
    _ = parts.add(image, .{ .x = -1, .y = -2 });
    _ = parts.add(image, .{ .x = 3, .y = 2 });
    const expanded = try parts.finish(testing.allocator, body, &.{});
    defer testing.allocator.free(expanded.bitmap.pixels);
    try testing.expectEqual(-1, expanded.x);
    try testing.expectEqual(-2, expanded.y);
    try testing.expectEqual(6, expanded.bitmap.width);
    try testing.expectEqual(6, expanded.bitmap.height);
    try testing.expectEqual(255, expanded.bitmap.at(0, 0).g);
    try testing.expectEqual(10, expanded.bitmap.at(2, 2).g);
    try testing.expectEqual(255, expanded.bitmap.at(5, 5).g);
    try testing.expectEqual(0, expanded.bitmap.at(5, 0).a);
}

pub fn silhouette(self: *const Overlays, a: std.mem.Allocator, base: sm.Bitmap) ![]const u8 {
    if (self.outside) return &.{};
    for (base.pixels, 0..) |p, i| {
        if (p.a != 0) continue;
        const data = try a.alloc(u8, base.pixels.len);
        @memset(data[0..i], 255);
        for (base.pixels[i..], data[i..]) |pixel, *alpha| alpha.* = pixel.a;
        return data;
    }
    return &.{};
}

pub fn add(self: *Overlays, image: sm.Bitmap, point: m.Point) m.Rect {
    self.items[self.len] = .{ .image = image, .point = point };
    self.len += 1;
    return .{ .left = point.x, .top = point.y, .right = point.x + @as(i32, @intCast(image.width)), .bottom = point.y + @as(i32, @intCast(image.height)) };
}

pub fn finish(self: *const Overlays, a: std.mem.Allocator, base: sm.Bitmap, alpha: []const u8) !sm.Canvas {
    var canvas = sm.Canvas{ .bitmap = base };
    if (self.outside) {
        var right: i32 = @intCast(base.width);
        var bottom: i32 = @intCast(base.height);
        for (self.items[0..self.len]) |item| {
            canvas.x = @min(canvas.x, item.point.x);
            canvas.y = @min(canvas.y, item.point.y);
            right = @max(right, item.point.x + @as(i32, @intCast(item.image.width)));
            bottom = @max(bottom, item.point.y + @as(i32, @intCast(item.image.height)));
        }
        const width: u32 = @intCast(right - canvas.x);
        const height: u32 = @intCast(bottom - canvas.y);
        if (width != base.width or height != base.height) {
            canvas.bitmap = try sm.Bitmap.init(a, width, height);
            @memset(canvas.bitmap.pixels, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
            for (0..base.height) |y| {
                const start = (y + @as(usize, @intCast(-canvas.y))) * width + @as(usize, @intCast(-canvas.x));
                @memcpy(canvas.bitmap.pixels[start..][0..base.width], base.pixels[y * base.width ..][0..base.width]);
            }
        }
    }
    for (self.items[0..self.len]) |item| {
        const at: m.Point = .{ .x = item.point.x - canvas.x, .y = item.point.y - canvas.y };
        if (alpha.len == 0) paint.image(canvas.bitmap, item.image, at, self.outside) else paint.imageMasked(canvas.bitmap, item.image, at, alpha);
    }
    return canvas;
}
