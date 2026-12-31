const std = @import("std");
const model = @import("model.zig");
const png = @import("png.zig");
const Axes = @import("../desktop/scaling.zig").Axes;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Bitmap = model.Bitmap;
const Pixel = model.Pixel;

pub const encode = png.encode;

/// Resolve transparency before any clipping. Black paint defaults to on
/// only in legacy key mode, for both Shell and Balloon artwork.
pub fn prepare(arena: Allocator, data: Bytes, pna: ?Bytes, mode: model.Alpha, asis: bool) !Bitmap {
    return prepareWithOptions(arena, data, pna, mode, asis, mode == .key);
}

/// A PNA or embedded alpha can reveal keyed pixels. Decide their color
/// independently of the alpha source, before palette indices are lost.
pub fn prepareWithOptions(arena: Allocator, data: Bytes, pna: ?Bytes, mode: model.Alpha, asis: bool, paint_black: bool) !Bitmap {
    const keyed: png.Key = if (paint_black) .clear_black else .clear;
    const revealed: png.Key = if (paint_black) .black else .none;
    const decoded = try png.decodeWithPaletteKey(arena, data, if (asis) .{} else .{
        .with_alpha = if (mode == .key and pna == null) keyed else revealed,
        .without_alpha = if (pna != null) revealed else if (mode == .full) .none else keyed,
    });
    const bitmap = decoded.bitmap;
    errdefer arena.free(bitmap.pixels);
    if (asis) {
        if (decoded.has_alpha) for (bitmap.pixels) |*p| {
            p.a = 255;
        };
        return bitmap;
    }
    // Self/full prefer an embedded alpha channel over a companion PNA.
    if (mode != .key and decoded.has_alpha) return bitmap;
    if (pna) |bytes| {
        const mask = (try png.decode(arena, bytes)).bitmap;
        defer arena.free(mask.pixels);
        // SSP anchors even a mismatched PNA at (0, 0), with zero alpha outside it.
        const width = @min(bitmap.width, mask.width);
        const height = @min(bitmap.height, mask.height);
        for (0..height) |y| {
            const row = bitmap.pixels[y * bitmap.width ..][0..bitmap.width];
            const gray = mask.pixels[y * mask.width ..][0..width];
            for (row[0..width], gray) |*p, g| p.a = g.r;
            for (row[width..]) |*p| p.a = 0;
        }
        for (bitmap.pixels[height * bitmap.width ..]) |*p| p.a = 0;
    }
    return bitmap;
}

pub const Size = struct {
    width: u32,
    height: u32,
    flip_x: bool = false,
    flip_y: bool = false,
};

// Retain the original decimal ratio until each axis is floored. Computing an
// automatic axis from a floating-point pixel length can lose a whole pixel.
const Ratio = struct {
    numerator: u64,
    denominator: u128,
    flip: bool,

    fn parse(text: Bytes, reference: u32, allow_percent: bool) !Ratio {
        const percent = std.mem.endsWith(u8, text, "%");
        if (percent and !allow_percent) return error.InvalidScale;
        const suffix: usize = if (percent) 1 else if (std.ascii.endsWithIgnoreCase(text, "px")) 2 else 0;
        const number = text[0 .. text.len - suffix];
        const negative = std.mem.startsWith(u8, number, "-");
        const digits = if (negative or std.mem.startsWith(u8, number, "+")) number[1..] else number;
        if (digits.len == 0 or std.mem.eql(u8, digits, ".")) return error.InvalidScale;
        var value: u64 = 0;
        var divisor: u64 = 1;
        var fraction = false;
        for (digits) |c| {
            if (c == '.' and !fraction) {
                fraction = true;
                continue;
            }
            if (!std.ascii.isDigit(c)) return error.InvalidScale;
            value = std.math.mul(u64, value, 10) catch return error.InvalidScale;
            value = std.math.add(u64, value, c - '0') catch return error.InvalidScale;
            if (fraction) divisor = std.math.mul(u64, divisor, 10) catch return error.InvalidScale;
        }
        return .{
            .numerator = value,
            .denominator = @as(u128, divisor) * (if (percent) @as(u32, 100) else reference),
            .flip = negative and value != 0,
        };
    }

    fn dimension(self: Ratio, original: u32) !u32 {
        const pixels = @as(u128, original) * self.numerator;
        if (pixels > 4096 * self.denominator) return error.InvalidScale;
        return @intCast(@max(1, pixels / self.denominator));
    }
};

fn scaled(width: u32, height: u32, scale: model.Scale) !Size {
    const x = std.mem.trim(u8, scale.x, " \t");
    const y = std.mem.trim(u8, scale.y, " \t");

    // Reference-side scaling: "max"/"min" without a side mean "long".
    const shrink_only = std.ascii.endsWithIgnoreCase(y, "max");
    const enlarge_only = std.ascii.endsWithIgnoreCase(y, "min");
    const side = if (shrink_only or enlarge_only) y[0 .. y.len - 3] else y;
    const short = std.ascii.eqlIgnoreCase(side, "short");
    if (short or std.ascii.eqlIgnoreCase(side, "long") or ((shrink_only or enlarge_only) and side.len == 0)) {
        const reference = if (short) @min(width, height) else @max(width, height);
        const ratio = try Ratio.parse(x, reference, false);
        if (ratio.numerator == 0) return error.InvalidScale;
        if ((shrink_only and ratio.numerator >= ratio.denominator) or (enlarge_only and ratio.numerator <= ratio.denominator)) {
            _ = try ratio.dimension(reference);
            return .{ .width = width, .height = height, .flip_x = ratio.flip, .flip_y = ratio.flip };
        }
        return .{
            .width = try ratio.dimension(width),
            .height = try ratio.dimension(height),
            .flip_x = ratio.flip,
            .flip_y = ratio.flip,
        };
    }

    const sx = try Ratio.parse(x, width, true);
    const sy = try Ratio.parse(y, height, true);
    if (sx.numerator == 0 and sy.numerator == 0) return error.InvalidScale;
    return .{
        .width = try (if (sx.numerator == 0) sy else sx).dimension(width),
        .height = try (if (sy.numerator == 0) sx else sy).dimension(height),
        .flip_x = sx.flip,
        .flip_y = sy.flip,
    };
}

fn edge(value: i32, limit: u32) u32 {
    return @min(@as(u32, @intCast(@max(0, value))), limit);
}

const View = struct {
    pixels: []const Pixel,
    stride: u32,
    width: u32,
    height: u32,
};

// Coefficients for one destination coordinate. Work in premultiplied color
// while filtering, so hidden RGB in transparent pixels cannot tint an edge.
pub const Filter = struct {
    first: usize,
    weights: []const u32,
    total: u32,

    pub fn init(input: u32, output: u32, index: u32, buf: []u32) Filter {
        if (input < output * 2) {
            // Pixel centers, with SSP's truncated fixed-point step and fraction.
            const step = (input << 16) / output;
            const pos = (index * step + step / 2) -| 32768;
            const first = pos >> 16;
            if (first + 1 >= input) return .{ .first = first, .weights = &.{1}, .total = 1 };
            const frac = (pos >> 8) & 255;
            buf[0] = 256 - frac;
            buf[1] = frac;
            return .{ .first = first, .weights = buf[0..2], .total = 256 };
        }

        // At reductions of 2x or more, widen the triangle to cover the
        // source footprint. Fold out-of-bounds taps onto the edge pixels.
        const step: i64 = 2 * output;
        const center: i64 = (index * 2 + 1) * input - output;
        const radius: i64 = 2 * input;
        const start = @divFloor(center - radius, step) + 1;
        const end = @divFloor(center + radius - 1, step);
        const first = @max(0, start);
        const last = @min(input - 1, end);
        const weights = buf[0..@intCast(last - first + 1)];
        @memset(weights, 0);
        var sum: u64 = 0;
        var tap = start;
        while (tap <= end) : (tap += 1) {
            const weight: u32 = @intCast(radius - @as(i64, @intCast(@abs(tap * step - center))));
            weights[@intCast(std.math.clamp(tap, first, last) - first)] += weight;
            sum += weight;
        }
        // Round cumulative weights to conserve total intensity. Increase
        // precision for very wide filters to avoid dropping entire texels.
        const total: u32 = if (weights.len > 256) 65536 else 256;
        var cumulative: u64 = 0;
        var previous: u32 = 0;
        for (weights) |*weight| {
            cumulative += weight.*;
            const next: u32 = @intCast((cumulative * total + sum / 2) / sum);
            weight.* = next - previous;
            previous = next;
        }
        return .{ .first = @intCast(first), .weights = weights, .total = total };
    }

    fn sample(f: Filter, pixels: []const Pixel, step: usize, straight: bool) Pixel {
        var r: u32 = 0;
        var g: u32 = 0;
        var b: u32 = 0;
        var a: u32 = 0;
        for (f.weights, 0..) |weight, i| {
            var p = pixels[i * step];
            if (straight and p.a != 255) p = rescaleRgb(p, p.a, 255);
            r += weight * p.r;
            g += weight * p.g;
            b += weight * p.b;
            a += weight * p.a;
        }
        return .{
            .r = @intCast((r + f.total / 2) / f.total),
            .g = @intCast((g + f.total / 2) / f.total),
            .b = @intCast((b + f.total / 2) / f.total),
            .a = @intCast((a + f.total / 2) / f.total),
        };
    }
};

// SSP's scaler rounds to nearest, unlike the compositor's fixed-point
// conversion. Keep intermediate passes premultiplied; only restore once.
fn rescaleRgb(p: Pixel, multiplier: u16, divisor: u16) Pixel {
    return .{
        .r = @intCast((p.r * multiplier + divisor / 2) / divisor),
        .g = @intCast((p.g * multiplier + divisor / 2) / divisor),
        .b = @intCast((p.b * multiplier + divisor / 2) / divisor),
        .a = p.a,
    };
}

const Pass = enum { first, last, only };

fn stretch(arena: Allocator, src: View, dst: Bitmap, size: Size, opacity: u8, pass: Pass) !void {
    const vertical = src.height != dst.height;
    const input = if (vertical) src.height else src.width;
    const output = if (vertical) dst.height else dst.width;
    const step = if (vertical) src.stride else 1;
    const lines = if (vertical) dst.width else dst.height;
    const capacity = (input * 2 + output - 1) / output;
    var local: [16]u32 = undefined;
    const buf = if (capacity <= local.len) &local else try arena.alloc(u32, capacity);
    defer if (capacity > local.len) arena.free(buf);

    for (0..output) |i| {
        const filter = Filter.init(input, output, @intCast(i), buf);
        const first = filter.first * step;
        for (0..lines) |j| {
            const x = if (vertical) j else i;
            const y = if (vertical) i else j;
            const col = if (size.flip_x) dst.width - 1 - x else x;
            const row = if (size.flip_y) dst.height - 1 - y else y;
            const offset = first + if (vertical) j else j * src.stride;
            var p = filter.sample(src.pixels[offset..], step, pass != .last);
            if (pass != .first) {
                if (p.a != 0 and p.a != 255) p = rescaleRgb(p, 255, p.a);
                p.a = @intCast((@as(u16, p.a) * opacity + 127) / 255);
            }
            dst.pixels[row * dst.width + col] = p;
        }
    }
}

const Geometry = struct { offset: usize, width: u32, height: u32, size: Size };

fn geometry(bitmap: anytype, element: model.Element) !Geometry {
    var left: u32 = 0;
    var top: u32 = 0;
    var width = bitmap.width;
    var height = bitmap.height;
    if (element.clip) |clip| {
        left = edge(clip.left, width);
        top = edge(clip.top, height);
        const right = edge(clip.right, width);
        const bottom = edge(clip.bottom, height);
        if (left >= right or top >= bottom) return error.InvalidClipping;
        width = right - left;
        height = bottom - top;
    }
    const size: Size = if (element.scale) |s| try scaled(width, height, s) else .{ .width = width, .height = height };
    return .{
        .offset = top * bitmap.width + left,
        .width = width,
        .height = height,
        .size = size,
    };
}

pub fn displayElement(buf: *[2][16]u8, scale: Axes, alpha: u8) model.Element {
    return .{
        .id = 0,
        .method = "overlay",
        .file = "",
        .scale = if (std.meta.eql(scale, Axes{})) null else .{
            .x = Axes.text(&buf[0], scale.x, "%"),
            .y = Axes.text(&buf[1], scale.y, "%"),
        },
        .alpha = alpha,
    };
}

/// Geometry-only lookup from either a decoded Bitmap or its PNG header.
pub fn dimensions(bitmap: anytype, element: model.Element) !Size {
    return (try geometry(bitmap, element)).size;
}

/// Clip in source coordinates, then scale, reflect and apply opacity.
/// Identity transforms borrow the original pixels, which are never modified.
pub fn transform(arena: Allocator, bitmap: Bitmap, element: model.Element) !Bitmap {
    const plan = try geometry(bitmap, element);
    const width = plan.width;
    const height = plan.height;
    const view: View = .{ .pixels = bitmap.pixels[plan.offset..], .stride = bitmap.width, .width = width, .height = height };
    const size = plan.size;
    const resample = size.width != width or size.height != height;
    if (!resample and !size.flip_x and !size.flip_y and element.alpha == 255 and width == bitmap.width and height == bitmap.height)
        return bitmap;

    const output = try Bitmap.init(arena, size.width, size.height);
    errdefer arena.free(output.pixels);
    if (resample) {
        if (size.width != width and size.height != height) {
            // Apply the more reductive axis first to minimize scratch space.
            const horizontal = size.width * height <= width * size.height;
            const mid = try Bitmap.init(arena, if (horizontal) size.width else width, if (horizontal) height else size.height);
            defer arena.free(mid.pixels);
            try stretch(arena, view, mid, .{ .width = mid.width, .height = mid.height }, 255, .first);
            try stretch(arena, .{ .pixels = mid.pixels, .stride = mid.width, .width = mid.width, .height = mid.height }, output, size, element.alpha, .last);
        } else try stretch(arena, view, output, size, element.alpha, .only);
        return output;
    }

    for (0..height) |row| {
        const y = if (size.flip_y) height - 1 - row else row;
        const src = view.pixels[y * view.stride ..][0..width];
        const dst = output.pixels[row * width ..][0..width];
        if (!size.flip_x and element.alpha == 255) {
            @memcpy(dst, src);
            continue;
        }
        for (dst, 0..) |*pixel, col| {
            pixel.* = src[if (size.flip_x) width - 1 - col else col];
            pixel.a = @intCast((@as(u16, pixel.a) * element.alpha + 127) / 255);
        }
    }
    return output;
}

const testing = std.testing;
const sample_element: model.Element = .{ .id = 0, .method = "overlay", .file = "face.png" };

fn swatch(r: u8, a: u8) Pixel {
    return .{ .r = r, .g = 23, .b = 37, .a = a };
}

// RGB (no tRNS), three pixels: #070809, #07080a, #070809.
const rgb_png =
    "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52" ++
    "\x00\x00\x00\x03\x00\x00\x00\x01\x08\x02\x00\x00\x00\x94\x82\x83" ++
    "\xe3\x00\x00\x00\x10\x49\x44\x41\x54\x78\x9c\x63\x60\xe7\xe0\x64" ++
    "\xe7\xe0\x02\x92\x00\x01\x70\x00\x4a\xb4\xdd\x95\xdb\x00\x00\x00" ++
    "\x00\x49\x45\x4e\x44\xae\x42\x60\x82";

test "self falls back to the exact upper-left RGB key; full keeps all RGB opaque" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]model.Alpha{ .key, .self }) |mode| {
        const result = try prepare(arena.allocator(), rgb_png, null, mode, false);
        try testing.expectEqual(0, result.pixels[0].a);
        try testing.expectEqual(255, result.pixels[1].a);
        try testing.expectEqual(0, result.pixels[2].a);
    }
    const full = try prepare(arena.allocator(), rgb_png, null, .full, false);
    for (full.pixels) |p| try testing.expectEqual(255, p.a);
}

test "RGBA keeps embedded transparency in self and full but not key or asis" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pixels = [_]Pixel{ swatch(3, 137), swatch(4, 0), swatch(3, 255) };
    const data = try encode(a, .{ .width = 3, .height = 1, .pixels = &pixels });
    for ([_]model.Alpha{ .self, .full }) |mode| {
        const actual = try prepare(a, data, null, mode, false);
        try testing.expectEqualSlices(Pixel, &pixels, actual.pixels);
        const with_mask = try prepare(a, data, rgb_png, mode, false);
        try testing.expectEqualSlices(Pixel, &pixels, with_mask.pixels);
    }
    const key = try prepare(a, data, null, .key, false);
    const clear: Pixel = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    try testing.expectEqualSlices(Pixel, &.{ clear, swatch(4, 255), clear }, key.pixels);
    const asis = try prepare(a, data, "not a mask", .self, true);
    try testing.expectEqualSlices(Pixel, &.{ swatch(3, 255), swatch(4, 255), swatch(3, 255) }, asis.pixels);
}

test "PNA grayscale replaces key transparency, including for the upper-left color" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mask = [_]Pixel{
        .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .{ .r = 0, .g = 0, .b = 0, .a = 255 },
        .{ .r = 91, .g = 91, .b = 91, .a = 255 },
    };
    const pna = try encode(a, .{ .width = 3, .height = 1, .pixels = &mask });
    for ([_]model.Alpha{ .key, .self, .full }) |mode| {
        const result = try prepare(a, rgb_png, pna, mode, false);
        try testing.expectEqual(255, result.pixels[0].a);
        try testing.expectEqual(0, result.pixels[1].a);
        try testing.expectEqual(91, result.pixels[2].a);
        try testing.expectEqual(@as(u8, if (mode == .key) 0 else 9), result.pixels[2].b);
    }
}

test "PNA clips each row to the PNG and leaves uncovered pixels transparent" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pixels: [9]Pixel = @splat(swatch(30, 255));
    pixels[0] = swatch(0, 255);
    const data = try encode(a, .{ .width = 3, .height = 3, .pixels = &pixels });
    var mask: [4]Pixel = undefined;
    for (&mask, [_]u8{ 10, 20, 30, 40 }) |*p, gray| p.* = .{ .r = gray, .g = gray, .b = gray, .a = 255 };
    for ([_]struct { w: u32, h: u32, alpha: [9]u8 }{
        .{ .w = 2, .h = 2, .alpha = .{ 10, 20, 0, 30, 40, 0, 0, 0, 0 } },
        .{ .w = 4, .h = 1, .alpha = .{ 10, 20, 30, 0, 0, 0, 0, 0, 0 } },
        .{ .w = 1, .h = 4, .alpha = .{ 10, 0, 0, 20, 0, 0, 30, 0, 0 } },
    }) |case| {
        const pna = try encode(a, .{ .width = case.w, .height = case.h, .pixels = &mask });
        const result = try prepare(a, data, pna, .key, false);
        for (result.pixels, case.alpha) |p, alpha| try testing.expectEqual(alpha, p.a);
    }
}

test "paint_transparent_region_black disabled keeps keyed colors for an overriding PNA" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var white: [3]Pixel = @splat(.{ .r = 255, .g = 255, .b = 255, .a = 255 });
    const mask = try encode(a, .{ .width = 3, .height = 1, .pixels = &white });
    const visible = try prepareWithOptions(a, rgb_png, mask, .key, false, false);
    const keyed: Pixel = .{ .r = 7, .g = 8, .b = 9, .a = 255 };
    try testing.expectEqualSlices(Pixel, &.{ keyed, .{ .r = 7, .g = 8, .b = 10, .a = 255 }, keyed }, visible.pixels);
    const hidden = try prepareWithOptions(a, rgb_png, null, .key, false, false);
    try testing.expectEqual(Pixel{ .r = 7, .g = 8, .b = 9, .a = 0 }, hidden.pixels[2]);
    try testing.expectEqual(255, hidden.pixels[1].a);
}

test "clipping precedes percent scaling and alpha; flips preserve source pixels" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pixels = [_]Pixel{
        swatch(0, 255), swatch(1, 255), swatch(2, 0),
        swatch(3, 255), swatch(4, 128), swatch(5, 64),
    };
    const original = pixels;
    const src: Bitmap = .{ .width = 3, .height = 2, .pixels = &pixels };
    var el = sample_element;
    el.clip = .{ .left = 1, .top = 0, .right = 3, .bottom = 2 };
    el.scale = .{ .x = "-100%", .y = "-2px" };
    el.alpha = 128;
    const out = try transform(arena.allocator(), src, el);
    try testing.expectEqual(2, out.width);
    try testing.expectEqual(2, out.height);
    try testing.expectEqualSlices(Pixel, &.{ swatch(5, 32), swatch(4, 64), swatch(2, 0), swatch(1, 128) }, out.pixels);
    try testing.expectEqualSlices(Pixel, &original, &pixels);
}

test "scale respects both automatic axes, portrait reference sides and min/max constraints" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pixels: [8]Pixel = @splat(swatch(79, 125));
    const portrait: Bitmap = .{ .width = 2, .height = 4, .pixels = &pixels };
    const Case = struct { x: Bytes, y: Bytes, w: u32, h: u32 };
    for ([_]Case{
        .{ .x = "150%", .y = "0", .w = 3, .h = 6 },
        .{ .x = "0", .y = "2px", .w = 1, .h = 2 },
        .{ .x = "0", .y = "3px", .w = 1, .h = 3 },
        .{ .x = "4", .y = "short", .w = 4, .h = 8 },
        .{ .x = "2", .y = "long", .w = 1, .h = 2 },
        .{ .x = "2", .y = "min", .w = 2, .h = 4 },
        .{ .x = "6", .y = "max", .w = 2, .h = 4 },
        .{ .x = "2", .y = "longmax", .w = 1, .h = 2 },
        .{ .x = "3px", .y = "shortmin", .w = 3, .h = 6 },
        .{ .x = "3", .y = "shortmax", .w = 2, .h = 4 },
        .{ .x = "8", .y = "longmin", .w = 4, .h = 8 },
    }) |case| {
        var el = sample_element;
        el.scale = .{ .x = case.x, .y = case.y };
        const out = try transform(arena.allocator(), portrait, el);
        try testing.expectEqual(case.w, out.width);
        try testing.expectEqual(case.h, out.height);
        const corner = if (case.w == 2 and case.h == 4)
            swatch(79, 125)
        else
            Pixel{ .r = 80, .g = 22, .b = 37, .a = 125 };
        try testing.expectEqual(corner, out.at(out.width - 1, out.height - 1).*);
    }
}

test "automatic percentage scaling does not lose an exact pixel on the other axis" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pixels: [56 * 100]Pixel = @splat(swatch(1, 255));
    var el = sample_element;
    el.scale = .{ .x = "29%", .y = "0" };
    const portrait = try transform(arena.allocator(), .{ .width = 56, .height = 100, .pixels = &pixels }, el);
    try testing.expectEqual(16, portrait.width);
    try testing.expectEqual(29, portrait.height);
    el.scale = .{ .x = "0", .y = "-29%" };
    const landscape = try transform(arena.allocator(), .{ .width = 100, .height = 56, .pixels = &pixels }, el);
    try testing.expectEqual(29, landscape.width);
    try testing.expectEqual(16, landscape.height);
    el.scale = .{ .x = "4.1%", .y = "1" };
    const fractional = try transform(arena.allocator(), .{ .width = 3000, .height = 1, .pixels = pixels[0..3000] }, el);
    try testing.expectEqual(123, fractional.width);
}

test "negative reference size reverses both axes, unlike a negative horizontal size" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pixels = [_]Pixel{ swatch(1, 255), swatch(2, 255), swatch(3, 255), swatch(4, 255) };
    const src: Bitmap = .{ .width = 2, .height = 2, .pixels = &pixels };
    var el = sample_element;
    el.scale = .{ .x = "-2", .y = "long" };
    const reverse = try transform(arena.allocator(), src, el);
    try testing.expectEqualSlices(Pixel, &.{ pixels[3], pixels[2], pixels[1], pixels[0] }, reverse.pixels);
    el.scale = .{ .x = "-2", .y = "0" };
    const mirror = try transform(arena.allocator(), src, el);
    try testing.expectEqualSlices(Pixel, &.{ pixels[1], pixels[0], pixels[3], pixels[2] }, mirror.pixels);
}

test "SSP scaling downsamples the complete cropped area and interpolates enlargement" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const red: Pixel = .{ .r = 255, .g = 0, .b = 0, .a = 255 };
    const green: Pixel = .{ .r = 0, .g = 255, .b = 0, .a = 255 };
    const blue: Pixel = .{ .r = 0, .g = 0, .b = 255, .a = 255 };
    var pixels = [_]Pixel{ red, green, blue };
    const src: Bitmap = .{ .width = 3, .height = 1, .pixels = &pixels };
    var el = sample_element;
    el.scale = .{ .x = "50%", .y = "1" };
    const small = try transform(arena.allocator(), src, el);
    try testing.expectEqual(1, small.width);
    try testing.expectEqual(Pixel{ .r = 85, .g = 86, .b = 85, .a = 255 }, small.pixels[0]);
    el.clip = .{ .left = 1, .top = 0, .right = 4, .bottom = 1 };
    el.scale = .{ .x = "3", .y = "1" };
    const large = try transform(arena.allocator(), src, el);
    try testing.expectEqualSlices(Pixel, &.{ green, .{ .r = 0, .g = 128, .b = 127, .a = 255 }, blue }, large.pixels);
}

test "SSP keyed primary reduction rounds premultiplied colors before straight composition" {
    const blend = @import("blend.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pixels = [_]Pixel{
        .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        .{ .r = 0, .g = 255, .b = 0, .a = 255 },
        .{ .r = 0, .g = 0, .b = 255, .a = 255 },
    };
    var el = sample_element;
    el.scale = .{ .x = "50%", .y = "1" };
    const out = try transform(arena.allocator(), .{ .width = 3, .height = 1, .pixels = &pixels }, el);
    const rendered = blend.unpremultiply(blend.premultiply(out.pixels[0]));
    try testing.expectEqual(Pixel{ .r = 0, .g = 129, .b = 127, .a = 170 }, rendered);
}

test "SSP translucent scaling rounds each tap and restores straight color only before drawing" {
    const blend = @import("blend.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pixels = [_]Pixel{
        .{ .r = 210, .g = 99, .b = 67, .a = 152 },
        .{ .r = 145, .g = 230, .b = 39, .a = 65 },
        .{ .r = 67, .g = 121, .b = 252, .a = 233 },
    };
    const src: Bitmap = .{ .width = 3, .height = 1, .pixels = &pixels };
    var el = sample_element;
    const Case = struct { width: Bytes, rendered: []const Pixel };
    for ([_]Case{
        .{ .width = "1", .rendered = &.{.{ .r = 125, .g = 129, .b = 158, .a = 150 }} },
        .{ .width = "2", .rendered = &.{
            .{ .r = 202, .g = 115, .b = 64, .a = 130 },
            .{ .r = 72, .g = 130, .b = 233, .a = 191 },
        } },
        .{ .width = "4", .rendered = &.{
            .{ .r = 209, .g = 98, .b = 67, .a = 152 },
            .{ .r = 182, .g = 153, .b = 54, .a = 98 },
            .{ .r = 91, .g = 157, .b = 185, .a = 128 },
            .{ .r = 66, .g = 120, .b = 251, .a = 233 },
        } },
    }) |case| {
        el.scale = .{ .x = case.width, .y = "1" };
        const out = try transform(arena.allocator(), src, el);
        for (out.pixels, case.rendered) |p, expected| {
            try testing.expectEqual(expected, blend.unpremultiply(blend.premultiply(p)));
        }
        if (out.width == 1) {
            const base = blend.premultiply(.{ .r = 0, .g = 100, .b = 220, .a = 190 });
            const overlay = blend.applySourceAt(.overlay, base, out.pixels[0], 0, 0);
            try testing.expectEqual(Pixel{ .r = 82, .g = 118, .b = 178, .a = 228 }, blend.unpremultiply(overlay));
        }
    }
}

test "two-axis resampling respects source stride, flips after cropping, and applies opacity once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pixels = [_]Pixel{
        swatch(0, 255),
        .{ .r = 255, .g = 0, .b = 0, .a = 255 },
        .{ .r = 0, .g = 0, .b = 255, .a = 255 },
        swatch(0, 255),
        .{ .r = 0, .g = 255, .b = 0, .a = 255 },
        .{ .r = 255, .g = 255, .b = 255, .a = 255 },
    };
    var el = sample_element;
    el.alpha = 128;
    el.clip = .{ .left = 1, .top = 0, .right = 3, .bottom = 2 };
    el.scale = .{ .x = "3", .y = "-3" };
    const out = try transform(arena.allocator(), .{ .width = 3, .height = 2, .pixels = &pixels }, el);
    try testing.expectEqual(Pixel{ .r = 127, .g = 255, .b = 127, .a = 128 }, out.at(1, 0).*);
    try testing.expectEqual(Pixel{ .r = 128, .g = 127, .b = 0, .a = 128 }, out.at(0, 1).*);
    try testing.expectEqual(Pixel{ .r = 0, .g = 0, .b = 255, .a = 128 }, out.at(2, 2).*);
}

test "wide reductions include neighbors beyond the central pair" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pixels = [_]Pixel{
        .{ .r = 255, .g = 0, .b = 0, .a = 255 },
        .{ .r = 0, .g = 255, .b = 0, .a = 255 },
        .{ .r = 0, .g = 0, .b = 255, .a = 255 },
        .{ .r = 0, .g = 0, .b = 0, .a = 255 },
        .{ .r = 0, .g = 0, .b = 0, .a = 255 },
    };
    var el = sample_element;
    el.scale = .{ .x = "2", .y = "1" };
    const out = try transform(arena.allocator(), .{ .width = 5, .height = 1, .pixels = &pixels }, el);
    try testing.expectEqualSlices(Pixel, &.{
        .{ .r = 102, .g = 93, .b = 51, .a = 255 },
        .{ .r = 0, .g = 10, .b = 51, .a = 255 },
    }, out.pixels);
}

test "scaled edge uses premultiplied color and does not bleed transparent blue" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var pixels = [_]Pixel{
        .{ .r = 255, .g = 0, .b = 0, .a = 255 },
        .{ .r = 0, .g = 0, .b = 255, .a = 0 },
    };
    var el = sample_element;
    el.scale = .{ .x = "1", .y = "3" };
    const src: Bitmap = .{ .width = 1, .height = 2, .pixels = &pixels };
    const out = try transform(arena.allocator(), src, el);
    try testing.expectEqual(Pixel{ .r = 255, .g = 0, .b = 0, .a = 128 }, out.pixels[1]);
    try testing.expectEqual(0, out.pixels[2].a);
}

test "invalid scaling and empty clip fail before allocation" {
    var pixels = [_]Pixel{swatch(12, 255)};
    const src: Bitmap = .{ .width = 1, .height = 1, .pixels = &pixels };
    var el = sample_element;
    for ([_]model.Scale{
        .{ .x = "4097", .y = "1" },
        .{ .x = "100%", .y = "short" },
        .{ .x = "0", .y = "0" },
        .{ .x = "18446744073709551616%", .y = "1" },
        .{ .x = "2.5.5%", .y = "1" },
        .{ .x = "1", .y = "large" },
    }) |scale| {
        el.scale = scale;
        try testing.expectError(error.InvalidScale, transform(testing.allocator, src, el));
    }
    el.scale = null;
    el.clip = .{ .left = 1, .top = 0, .right = 1, .bottom = 1 };
    try testing.expectError(error.InvalidClipping, transform(testing.allocator, src, el));
}
