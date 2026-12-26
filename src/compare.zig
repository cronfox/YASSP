const std = @import("std");
const model = @import("surface/model.zig");
const Pixel = model.Pixel;
const Bitmap = model.Bitmap;
const testing = std.testing;

pub const Difference = struct {
    count: usize = 0,
    max_delta: u8 = 0,
    first: ?struct { x: usize, y: usize, actual: Pixel, expected: Pixel } = null,
};

/// The RGB under a fully transparent pixel is immaterial to display. No
/// tolerance is applied to alpha or to RGB in any nontransparent pixel.
pub fn pixels(actual: Bitmap, expected: Bitmap) !Difference {
    if (actual.width != expected.width or actual.height != expected.height) return error.SizeMismatch;
    var diff: Difference = .{};
    for (actual.pixels, expected.pixels, 0..) |a, b, i| {
        if ((a.a == 0 and b.a == 0) or std.meta.eql(a, b)) continue;
        diff.count += 1;
        if (diff.first == null) diff.first = .{
            .x = i % actual.width,
            .y = i / actual.width,
            .actual = a,
            .expected = b,
        };
        inline for (.{ "r", "g", "b", "a" }) |field| {
            const l = @field(a, field);
            const r = @field(b, field);
            diff.max_delta = @max(diff.max_delta, @max(l, r) - @min(l, r));
        }
    }
    return diff;
}

test "compare skips hidden RGB but counts a visible RGB or alpha difference once" {
    var a = [_]Pixel{
        .{ .r = 71, .g = 90, .b = 100, .a = 0 },
        .{ .r = 0, .g = 1, .b = 2, .a = 255 },
        .{ .r = 5, .g = 2, .b = 0, .a = 127 },
        .{ .r = 0, .g = 0, .b = 0, .a = 0 },
    };
    var b = a;
    b[0].r = 255;
    b[2].r = 2;
    b[2].b = 6;
    b[3].a = 8;
    const left: Bitmap = .{ .width = 2, .height = 2, .pixels = &a };
    const right: Bitmap = .{ .width = 2, .height = 2, .pixels = &b };
    const diff = try pixels(left, right);
    try testing.expectEqual(2, diff.count);
    try testing.expectEqual(8, diff.max_delta);
    try testing.expectEqual(0, diff.first.?.x);
    try testing.expectEqual(1, diff.first.?.y);
    try testing.expectEqual(0, (try pixels(left, left)).count);
    try testing.expectError(error.SizeMismatch, pixels(left, .{ .width = 4, .height = 1, .pixels = &b }));
}
