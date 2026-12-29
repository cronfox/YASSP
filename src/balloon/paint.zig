//! Fixed-size, straight RGBA8 Balloon layers. All rectangles are half-open.
const std = @import("std");
const m = @import("model.zig");
const sm = @import("../surface/model.zig");
const Pixel = sm.Pixel;

const clear = Pixel{ .r = 0, .g = 0, .b = 0, .a = 0 };

fn rgba(color: m.Color, alpha: u8) Pixel {
    return .{ .r = color.r, .g = color.g, .b = color.b, .a = alpha };
}

fn bounds(bitmap: sm.Bitmap) m.Rect {
    return .{ .left = 0, .top = 0, .right = @intCast(bitmap.width), .bottom = @intCast(bitmap.height) };
}

pub fn intersect(a: m.Rect, b: m.Rect) ?m.Rect {
    const rect = m.Rect{
        .left = @max(a.left, b.left),
        .top = @max(a.top, b.top),
        .right = @min(a.right, b.right),
        .bottom = @min(a.bottom, b.bottom),
    };
    return if (rect.left < rect.right and rect.top < rect.bottom) rect else null;
}

pub fn fill(dst: sm.Bitmap, rect: m.Rect, color: m.Color) void {
    const area = intersect(rect, bounds(dst)) orelse return;
    const width: usize = @intCast(area.width());
    var start = @as(usize, @intCast(area.top)) * dst.width + @as(usize, @intCast(area.left));
    var y = area.top;
    while (y < area.bottom) : (y += 1) {
        @memset(dst.pixels[start..][0..width], rgba(color, 255));
        start += dst.width;
    }
}

// Compose ink, optional shadow and backdrop in one step. Unlike the Shell's
// fixed-point premultiplied canvas, these layers are already straight RGBA;
// rounding through premultiplied bytes would lose color at low coverage.
fn over(dst: Pixel, ink: Pixel, shadow: Pixel, disjoint: bool) Pixel {
    if (ink.a == 255) return ink;
    if (ink.a == 0 and shadow.a == 0) return dst;
    if (dst.a == 0 and shadow.a == 0) return ink;

    // An outline rim is the area *outside* the ink. An offset shadow can
    // overlap the ink, so only its uncovered fraction contributes.
    const full = 255 * 255;
    const front = @as(u32, ink.a) * 255;
    const shade = @as(u32, shadow.a) * (if (disjoint) @as(u32, 255) else 255 - ink.a);
    const back = (full - front - shade) * dst.a;
    const total = (front + shade) * 255 + back;
    var result: Pixel = undefined;
    inline for (.{ "r", "g", "b" }) |channel| {
        const color = (front * @field(ink, channel) + shade * @field(shadow, channel)) * 255 + back * @field(dst, channel);
        @field(result, channel) = @intCast((color + total / 2) / total);
    }
    result.a = @intCast((total + full / 2) / full);
    return result;
}

pub fn image(dst: sm.Bitmap, src: sm.Bitmap, pos: m.Point, outside: bool) void {
    composite(dst, src, pos, outside, null);
}

/// A byte per destination pixel, captured before text or foreground artwork
/// could expose parts of the Balloon that were originally transparent.
pub fn imageMasked(dst: sm.Bitmap, src: sm.Bitmap, pos: m.Point, alpha: []const u8) void {
    std.debug.assert(alpha.len == dst.pixels.len);
    composite(dst, src, pos, false, alpha);
}

fn composite(dst: sm.Bitmap, src: sm.Bitmap, pos: m.Point, outside: bool, alpha: ?[]const u8) void {
    const area = intersect(bounds(dst), .{
        .left = pos.x,
        .top = pos.y,
        .right = pos.x +| @as(i32, @intCast(src.width)),
        .bottom = pos.y +| @as(i32, @intCast(src.height)),
    }) orelse return;
    var y = area.top;
    while (y < area.bottom) : (y += 1) {
        var x = area.left;
        while (x < area.right) : (x += 1) {
            const s = src.at(@intCast(x - pos.x), @intCast(y - pos.y)).*;
            if (s.a == 0) continue;
            const i = @as(usize, @intCast(y)) * dst.width + @as(usize, @intCast(x));
            if (alpha) |mask| if (mask[i] == 0) continue;
            const d = &dst.pixels[i];
            if (outside) {
                d.* = over(d.*, s, clear, false);
            } else if (d.a != 0) {
                // Source-atop: blend in straight color, keeping the silhouette.
                var backdrop = d.*;
                backdrop.a = 255;
                var result = over(backdrop, s, clear, false);
                result.a = d.a;
                d.* = result;
            }
        }
    }
}

// Maximum coverage gives a single continuous rim even where adjacent
// antialiased pixels overlap. Sample the full mask, not the clipped output.
fn coverage(mask: m.Mask, x: i32, y: i32, radius: i32) u8 {
    if (radius == 0) {
        if (x < 0 or x >= mask.width or y < 0 or y >= mask.height) return 0;
        return mask.pixels[@as(usize, @intCast(y)) * mask.stride + @as(usize, @intCast(x))];
    }
    const left = @max(0, x - radius);
    const right = @min(@as(i32, @intCast(mask.width)), x + radius + 1);
    const bottom = @min(@as(i32, @intCast(mask.height)), y + radius + 1);
    if (left >= right) return 0;
    var alpha: u8 = 0;
    var row = @max(0, y - radius);
    while (row < bottom) : (row += 1) {
        const start = @as(usize, @intCast(row)) * mask.stride;
        for (mask.pixels[start + @as(usize, @intCast(left)) .. start + @as(usize, @intCast(right))]) |a| {
            alpha = @max(alpha, a);
            if (alpha == 255) return alpha;
        }
    }
    return alpha;
}

pub fn text(dst: sm.Bitmap, mask: m.Mask, pos: m.Point, clip: m.Rect, font: m.Font) void {
    if (mask.width == 0 or mask.height == 0) return;
    const origin = m.Point{ .x = pos.x + mask.x, .y = pos.y + mask.y };
    const radius: i32 = @intFromBool(font.outline);
    const rim = font.shadow != null and font.shadow_style == .outline;
    const before = radius + @as(i32, @intFromBool(rim));
    const after = radius + @as(i32, @intFromBool(font.shadow != null));
    const area = intersect(intersect(bounds(dst), clip) orelse return, .{
        .left = origin.x - before,
        .top = origin.y - before,
        .right = origin.x + @as(i32, @intCast(mask.width)) + after,
        .bottom = origin.y + @as(i32, @intCast(mask.height)) + after,
    }) orelse return;

    var y = area.top;
    while (y < area.bottom) : (y += 1) {
        const v = y - origin.y;
        var x = area.left;
        while (x < area.right) : (x += 1) {
            const u = x - origin.x;
            const outer = coverage(mask, u, v, radius);
            const ink = if (font.outline) outer - coverage(mask, u, v, 0) else outer;
            var shadow = clear;
            if (font.shadow) |color| {
                if (rim) {
                    shadow = rgba(color, coverage(mask, u, v, radius + 1) - outer);
                } else {
                    const offset = coverage(mask, u - 1, v - 1, radius);
                    shadow = rgba(color, if (font.outline) offset - coverage(mask, u - 1, v - 1, 0) else offset);
                }
            }
            if (ink == 0 and shadow.a == 0) continue;
            const d = dst.at(@intCast(x), @intCast(y));
            d.* = over(d.*, rgba(font.color, ink), shadow, rim);
        }
    }
}

// UKADOC cursor/anchor.blendmethod names are Win32 ROP2 names without R2_.
// They are Boolean operations on the pen or brush and the existing RGB.
const RasterOp = enum {
    black,
    notmergepen,
    masknotpen,
    notcopypen,
    maskpennot,
    not,
    xorpen,
    notmaskpen,
    maskpen,
    notxorpen,
    nop,
    mergenotpen,
    copypen,
    mergepennot,
    mergepen,
    white,

    fn parse(name: m.Bytes) ?RasterOp {
        return std.StaticStringMapWithEql(RasterOp, std.ascii.eqlIgnoreCase).initEnum().get(name);
    }

    fn apply(op: RasterOp, d: u8, p: u8) u8 {
        return switch (op) {
            .black => 0,
            .notmergepen => ~(d | p),
            .masknotpen => d & ~p,
            .notcopypen => ~p,
            .maskpennot => ~d & p,
            .not => ~d,
            .xorpen => d ^ p,
            .notmaskpen => ~(d & p),
            .maskpen => d & p,
            .notxorpen => ~(d ^ p),
            .nop => d,
            .mergenotpen => d | ~p,
            .copypen => p,
            .mergepennot => ~d | p,
            .mergepen => d | p,
            .white => 255,
        };
    }
};

/// Resolve script arguments to static storage before the token arena expires.
pub fn blendName(name: m.Bytes) ?m.Bytes {
    if (std.ascii.eqlIgnoreCase(name, "none")) return "none";
    return @tagName(RasterOp.parse(name) orelse return null);
}

pub fn usesRasterOp(style: m.Decoration) bool {
    return (style.square or style.underline) and RasterOp.parse(style.blend) != null;
}

pub fn decorate(dst: sm.Bitmap, rect: m.Rect, clip: m.Rect, style: m.Decoration, vertical: bool) void {
    marker(dst, rect, clip, style, vertical, .whole);
}

/// Split a marker around a picture so its brush cannot erase the image and
/// the frame remains visible. Apply a raster operation only once per pixel.
pub fn marker(dst: sm.Bitmap, rect: m.Rect, clip: m.Rect, style: m.Decoration, vertical: bool, part: enum { whole, brush, frame }) void {
    if (part == .brush and !style.square) return;
    if (!style.square and !style.underline) return;
    var area = intersect(intersect(bounds(dst), clip) orelse return, rect) orelse return;
    // A vertical Japanese underline runs down the right side. Keep it
    // inside the border when both square and underline are requested.
    const line = (if (vertical) rect.right else rect.bottom) - 1 - @as(i32, @intFromBool(style.square));
    if (!style.square) {
        if (vertical) area.left = line else area.top = line;
        if (area.left >= area.right or area.top >= area.bottom) return;
    }
    const op = RasterOp.parse(style.blend);
    if (op == .nop) return;
    var y = area.top;
    while (y < area.bottom) : (y += 1) {
        var x = area.left;
        while (x < area.right) : (x += 1) {
            const edge = x == rect.left or x == rect.right - 1 or y == rect.top or y == rect.bottom - 1;
            const underline = style.underline and (if (vertical) x else y) == line;
            const frame = edge or underline;
            if (part != .whole and frame != (part == .frame)) continue;
            const color = if (frame) style.pen else style.brush;
            const d = dst.at(@intCast(x), @intCast(y));
            if (op) |rop| {
                d.r = rop.apply(d.r, color.r);
                d.g = rop.apply(d.g, color.g);
                d.b = rop.apply(d.b, color.b);
            } else {
                d.* = rgba(color, 255);
            }
        }
    }
}

test "balloon paint clips a marker to the silhouette unless outside is enabled" {
    const hidden = Pixel{ .r = 5, .g = 8, .b = 9, .a = 0 };
    const blue = Pixel{ .r = 0, .g = 0, .b = 255, .a = 2 };
    const red = Pixel{ .r = 255, .g = 0, .b = 0, .a = 128 };
    var data = [_]Pixel{ hidden, blue, hidden, blue };
    const dst = sm.Bitmap{ .width = 2, .height = 2, .pixels = &data };
    var part = [_]Pixel{ clear, clear, clear, clear, red, red };
    const src = sm.Bitmap{ .width = 3, .height = 2, .pixels = &part };
    image(dst, src, .{ .x = -1, .y = -1 }, false);
    image(dst, src, .{ .x = -1, .y = 0 }, true);
    try std.testing.expectEqualSlices(Pixel, &.{
        hidden, .{ .r = 128, .g = 0, .b = 127, .a = 2 },
        red,    .{ .r = 253, .g = 0, .b = 2, .a = 129 },
    }, &data);
}

test "balloon paint excludes ink outside the original silhouette from later decorations" {
    const ink = Pixel{ .r = 0, .g = 0, .b = 255, .a = 192 };
    const red = Pixel{ .r = 255, .g = 0, .b = 0, .a = 255 };
    var data: [6]Pixel = @splat(ink);
    const dst = sm.Bitmap{ .width = 3, .height = 2, .pixels = &data };
    var part: [4]Pixel = @splat(red);
    const src = sm.Bitmap{ .width = 4, .height = 1, .pixels = &part };
    imageMasked(dst, src, .{ .x = -1, .y = 1 }, &.{ 255, 0, 255, 0, 1, 0 });
    const painted = Pixel{ .r = 255, .g = 0, .b = 0, .a = 192 };
    try std.testing.expectEqualSlices(Pixel, &.{ ink, ink, ink, ink, painted, ink }, &data);
}

test "balloon paint clips padded glyphs with negative bearings and retains fractional ink" {
    const blue = Pixel{ .r = 0, .g = 0, .b = 255, .a = 128 };
    var data = [_]Pixel{ blue, clear, blue, blue, clear, clear };
    const dst = sm.Bitmap{ .width = 3, .height = 2, .pixels = &data };
    const mask = m.Mask{ .width = 4, .height = 2, .stride = 5, .x = -1, .y = -1, .pixels = &.{ 255, 128, 1, 255, 255, 255, 0, 255, 255, 255 } };
    text(dst, mask, .{ .x = 0, .y = 1 }, .{ .left = -8, .top = -3, .right = 2, .bottom = 4 }, .{ .color = .{ .r = 255 } });
    try std.testing.expectEqualSlices(Pixel, &.{
        .{ .r = 170, .g = 0, .b = 85, .a = 192 }, .{ .r = 255, .g = 0, .b = 0, .a = 1 },   blue,
        blue,                                     .{ .r = 255, .g = 0, .b = 0, .a = 255 }, clear,
    }, &data);
}

test "balloon paint draws an offset shadow from clipped ink and blends overlapping coverage" {
    var data: [4]Pixel = @splat(clear);
    const dst = sm.Bitmap{ .width = 2, .height = 2, .pixels = &data };
    const mask = m.Mask{ .width = 3, .height = 2, .stride = 3, .pixels = &.{ 128, 255, 0, 0, 128, 0 } };
    text(dst, mask, .{ .x = -1, .y = -1 }, .{ .left = 0, .top = 0, .right = 2, .bottom = 1 }, .{ .color = .{ .g = 255 }, .shadow = .{ .b = 255 } });
    try std.testing.expectEqualSlices(Pixel, &.{
        .{ .r = 0, .g = 170, .b = 85, .a = 192 }, .{ .r = 0, .g = 0, .b = 255, .a = 255 }, clear, clear,
    }, &data);
}

test "balloon paint outlines are hollow and shadow rims do not stack overlapping samples" {
    var data: [12]Pixel = @splat(clear);
    const dst = sm.Bitmap{ .width = 4, .height = 3, .pixels = &data };
    const mask = m.Mask{ .width = 2, .height = 1, .stride = 2, .pixels = &.{ 128, 128 } };
    const clip = m.Rect{ .left = 0, .top = 0, .right = 4, .bottom = 2 };
    const pos = m.Point{ .x = 1, .y = 1 };
    text(dst, mask, pos, clip, .{ .outline = true, .color = .{ .r = 255 } });
    try std.testing.expectEqual(Pixel{ .r = 255, .g = 0, .b = 0, .a = 128 }, data[1]);
    try std.testing.expectEqual(clear, data[5]);
    @memset(&data, clear);
    text(dst, mask, pos, clip, .{ .shadow = .{ .r = 12 }, .shadow_style = .outline });
    try std.testing.expectEqual(Pixel{ .r = 12, .g = 0, .b = 0, .a = 128 }, data[1]);
    try std.testing.expectEqual(clear, data[9]);
}

test "balloon paint hover uses the original border, brush, and vertical underline" {
    var data: [12]Pixel = @splat(clear);
    const dst = sm.Bitmap{ .width = 4, .height = 3, .pixels = &data };
    const clip = m.Rect{ .left = 0, .top = 0, .right = 4, .bottom = 2 };
    const rect = m.Rect{ .left = -1, .top = 0, .right = 3, .bottom = 3 };
    const hover = m.Decoration{ .square = true, .pen = .{ .r = 255 }, .brush = .{ .g = 255 } };
    decorate(dst, rect, clip, hover, false);
    const pen = Pixel{ .r = 255, .g = 0, .b = 0, .a = 255 };
    const brush = Pixel{ .r = 0, .g = 255, .b = 0, .a = 255 };
    try std.testing.expectEqualSlices(Pixel, &.{ pen, pen, pen, clear, brush, brush, pen, clear, clear, clear, clear, clear }, &data);
    decorate(dst, clip, rect, .{ .underline = true, .pen = .{ .b = 255 } }, true);
    try std.testing.expectEqual(clear, data[3]);
    decorate(dst, clip, clip, .{ .underline = true, .pen = .{ .b = 255 } }, true);
    try std.testing.expectEqual(Pixel{ .r = 0, .g = 0, .b = 255, .a = 255 }, data[7]);
    try std.testing.expectEqual(pen, data[6]);
}

test "balloon paint applies all ROP2 modes to existing ink without touching alpha" {
    // 0xf0 and 0xcc exercise all four pairs of bits in each operation.
    const cases = [_]struct { m.Bytes, u8 }{
        .{ "black", 0x00 },      .{ "notmergepen", 0x03 }, .{ "masknotpen", 0x0c }, .{ "notcopypen", 0x0f },
        .{ "maskpennot", 0x30 }, .{ "not", 0x33 },         .{ "xorpen", 0x3c },     .{ "notmaskpen", 0x3f },
        .{ "maskpen", 0xc0 },    .{ "notxorpen", 0xc3 },   .{ "nop", 0xcc },        .{ "mergenotpen", 0xcf },
        .{ "copypen", 0xf0 },    .{ "mergepennot", 0xf3 }, .{ "mergepen", 0xfc },   .{ "white", 0xff },
    };
    const rect = m.Rect{ .left = 0, .top = 0, .right = 3, .bottom = 3 };
    for (cases) |case| {
        var data: [9]Pixel = @splat(.{ .r = 0xcc, .g = 0xcc, .b = 0xcc, .a = 85 });
        const dst = sm.Bitmap{ .width = 3, .height = 3, .pixels = &data };
        const style = m.Decoration{ .square = true, .pen = .{ .r = 0xf0 }, .brush = .{ .b = 0xf0 }, .blend = case[0] };
        if (usesRasterOp(style)) decorate(dst, rect, rect, style, false);
        try std.testing.expectEqual(case[1], data[0].r);
        try std.testing.expectEqual(case[1], data[4].b);
        try std.testing.expectEqual(@as(u8, 85), data[4].a);
    }
}

test "balloon paint anchor underline honors nop and clipped vertical XOR" {
    const a = std.testing.allocator;
    var fields: m.Fields = .{};
    defer fields.base.deinit(a);
    try fields.base.put(a, "anchor.style", "underline");
    try fields.base.put(a, "anchor.blendmethod", "nop");
    try fields.base.put(a, "anchor.pen.color.r", "240");
    const ink = Pixel{ .r = 0xcc, .g = 5, .b = 7, .a = 85 };
    var data: [6]Pixel = @splat(ink);
    const dst = sm.Bitmap{ .width = 3, .height = 2, .pixels = &data };
    const rect = bounds(dst);
    var style = (try @import("styles.zig").resolve(&fields, .{})).hovered;
    decorate(dst, rect, rect, style, false);
    try std.testing.expectEqualSlices(Pixel, &.{ ink, ink, ink, ink, ink, ink }, &data);

    style.blend = "xorpen";
    const clip = m.Rect{ .left = 1, .top = 1, .right = 3, .bottom = 2 };
    if (usesRasterOp(style)) decorate(dst, rect, clip, style, true);
    const line = Pixel{ .r = 0x3c, .g = 5, .b = 7, .a = 85 };
    try std.testing.expectEqualSlices(Pixel, &.{ ink, ink, ink, ink, ink, line }, &data);
}

test "balloon paint split square and underline XOR each clipped pixel once" {
    const ink = Pixel{ .r = 0xcc, .g = 0, .b = 0, .a = 123 };
    var data: [6]Pixel = @splat(ink);
    const dst = sm.Bitmap{ .width = 3, .height = 2, .pixels = &data };
    const rect = m.Rect{ .left = 0, .top = -1, .right = 4, .bottom = 3 };
    const clip = m.Rect{ .left = 0, .top = 0, .right = 2, .bottom = 2 };
    const style = m.Decoration{ .square = true, .underline = true, .pen = .{ .r = 0xf0 }, .brush = .{ .b = 1 }, .blend = "xorpen" };
    marker(dst, rect, clip, style, false, .brush);
    marker(dst, rect, clip, style, false, .frame);
    const pen = Pixel{ .r = 0x3c, .g = 0, .b = 0, .a = 123 };
    const brush = Pixel{ .r = 0xcc, .g = 0, .b = 1, .a = 123 };
    try std.testing.expectEqualSlices(Pixel, &.{ pen, brush, ink, pen, pen, ink }, &data);
}

test "balloon paint input fill clips signed and empty rectangles" {
    var data: [4]Pixel = @splat(clear);
    const dst = sm.Bitmap{ .width = 2, .height = 2, .pixels = &data };
    fill(dst, .{ .left = -4, .top = 1, .right = 1, .bottom = 3 }, .{ .r = 11 });
    fill(dst, .{ .left = 3, .top = 0, .right = -1, .bottom = 42 }, .{ .r = 255 });
    try std.testing.expectEqualSlices(Pixel, &.{ clear, clear, .{ .r = 11, .g = 0, .b = 0, .a = 255 }, clear }, &data);
}
