const std = @import("std");
const Pixel = @import("model.zig").Pixel;
const Bytes = []const u8;

// UKADOC drawing methods. The quoted tags are also the canonical file spellings.
pub const Method = enum {
    replace,
    reduce,
    asis,
    interpolate,
    @"blend-dither",
    overlay,
    @"overlay-fast",
    @"blend-multiply",
    @"blend-multiply-fast",
    @"blend-screen",
    @"blend-screen-fast",
    @"blend-overlay",
    @"blend-overlay-fast",
    @"blend-add",
    @"blend-add-fast",
    @"blend-add-glow",
    @"blend-add-glow-fast",
    @"blend-soft-light",
    @"blend-soft-light-fast",
    @"blend-hard-light",
    @"blend-hard-light-fast",
    @"blend-color-dodge",
    @"blend-color-dodge-fast",
    @"blend-color-dodge-glow",
    @"blend-color-dodge-glow-fast",
    @"blend-color",
    @"blend-color-fast",
    @"blend-luminosity",
    @"blend-luminosity-fast",
    @"blend-hue",
    @"blend-hue-fast",
    @"blend-saturation",
    @"blend-saturation-fast",
    @"blend-vivid-light",
    @"blend-vivid-light-fast",
    @"blend-linear-light",
    @"blend-linear-light-fast",
    @"blend-pin-light",
    @"blend-pin-light-fast",
    @"blend-hard-mix",
    @"blend-hard-mix-fast",
    @"blend-darken",
    @"blend-darken-fast",
    @"blend-lighten",
    @"blend-lighten-fast",
    @"blend-darker-color",
    @"blend-darker-color-fast",
    @"blend-lighter-color",
    @"blend-lighter-color-fast",
    @"blend-color-burn",
    @"blend-color-burn-fast",
    @"blend-linear-burn",
    @"blend-linear-burn-fast",
    @"blend-difference",
    @"blend-difference-fast",
    @"blend-exclusion",
    @"blend-exclusion-fast",
    @"blend-subtract",
    @"blend-subtract-fast",
    @"blend-divide",
    @"blend-divide-fast",
};

const normal = blk: {
    const methods = std.enums.values(Method);
    var table: [methods.len]Method = undefined;
    for (methods, 0..) |method, i| {
        const name = @tagName(method);
        table[i] = if (std.mem.endsWith(u8, name, "-fast"))
            @field(Method, name[0 .. name.len - "-fast".len])
        else
            method;
    }
    break :blk table;
};

pub fn parse(name: Bytes) !Method {
    const Map = std.StaticStringMapWithEql(Method, std.ascii.eqlIgnoreCase);
    if (Map.initEnum().get(name)) |method| return method;
    const aliases = Map.initComptime(.{
        .{ "add", .overlay },
        .{ "bind", .overlay },
        .{ "overlayfast", .@"overlay-fast" },
        .{ "overlaymultiply", .@"blend-multiply-fast" },
        .{ "overlayscreen", .@"blend-screen-fast" },
    });
    return aliases.get(name) orelse error.UnsupportedDrawMethod;
}

fn rgba(r: u8, g: u8, b: u8, a: u8) Pixel {
    return .{ .r = r, .g = g, .b = b, .a = a };
}

// SSP's fixed-point opacity multiplier is (a + 1) / 256, not a / 255.
fn scale(c: u8, a: u8) u8 {
    return @intCast((c * (@as(u16, a) + 1)) >> 8);
}

pub fn premultiply(p: Pixel) Pixel {
    return rgba(scale(p.r, p.a), scale(p.g, p.a), scale(p.b, p.a), p.a);
}

pub fn opacity(p: Pixel, alpha: u8) Pixel {
    return rgba(scale(p.r, alpha), scale(p.g, alpha), scale(p.b, alpha), scale(p.a, alpha));
}

fn straight(c: u8, a: u8) u8 {
    return @intCast(@min(255, @as(u16, c) * 255 / a));
}

pub fn unpremultiply(p: Pixel) Pixel {
    if (p.a == 0) return rgba(0, 0, 0, 0);
    if (p.a == 255) return p;
    return rgba(straight(p.r, p.a), straight(p.g, p.a), straight(p.b, p.a), p.a);
}

/// Straight RGBA, sampled at the origin. Use applyAt for spatial dithering.
pub fn apply(method: Method, dst: Pixel, src: Pixel) Pixel {
    return applyAt(method, dst, src, 0, 0);
}

pub fn applyAt(method: Method, dst: Pixel, src: Pixel, x: u32, y: u32) Pixel {
    if (method == .replace) return src;
    if (method == .@"blend-dither") return dither(dst, src, x, y);
    if (method != .reduce) {
        if (src.a == 0) return dst;
        if (dst.a == 0) return if (normal[@backingInt(method)] == method) src else dst;
    }
    return unpremultiply(applySourceAt(method, premultiply(dst), src, x, y));
}

/// Straight source onto a premultiplied canvas. For ordinary overlay SSP
/// multiplies the source and adds the backdrop before dropping the low byte.
pub fn applySourceAt(method: Method, dst: Pixel, src: Pixel, x: u32, y: u32) Pixel {
    switch (method) {
        .overlay, .asis => {
            if (src.a == 0) return dst;
            if (src.a == 255) return src;
            // RGB and alpha round independently. Even RGB above alpha
            // contributes to subsequent layers before conversion to straight.
            return rgba(
                mix(src.r, dst.r, src.a),
                mix(src.g, dst.g, src.a),
                mix(src.b, dst.b, src.a),
                dst.a + scale(src.a, 255 - dst.a),
            );
        },
        .@"blend-dither" => return dither(dst, src, x, y),
        .replace => return premultiply(src),
        .reduce => return opacity(dst, src.a),
        .interpolate, .@"overlay-fast" => return applyPremultipliedAt(method, dst, premultiply(src), x, y),
        else => return composite(method, dst, src),
    }
}

// Fold four pairs of coordinate bits into the rank in a 16x16 Bayer tile.
// UKADOC does not specify a noise source. Ordered coverage is stable across frames.
fn dither(dst: Pixel, src: Pixel, x: u32, y: u32) Pixel {
    var rank: u8 = 0;
    inline for (0..4) |bit| {
        const pair = (((x ^ y) >> bit) & 1) * 2 + ((y >> bit) & 1);
        rank = (rank << 2) | @as(u8, @intCast(pair));
    }
    if (src.a != 255 and src.a <= rank) return dst;
    return rgba(src.r, src.g, src.b, 255);
}

/// Both inputs and the result use premultiplied RGBA. Do not unpremultiply
/// between layers: the discarded low bits would darken transparent edges.
pub fn applyPremultipliedAt(method: Method, dst: Pixel, src: Pixel, x: u32, y: u32) Pixel {
    if (method == .replace) return src;
    if (method == .reduce) return opacity(dst, src.a);
    if (src.a == 0) return dst;
    if (method == .@"blend-dither") return dither(dst, unpremultiply(src), x, y);
    const mode = normal[@backingInt(method)];
    const fast = mode != method;
    if (dst.a == 0) return if (fast) dst else src;

    const alpha = if (fast) dst.a else dst.a + scale(src.a, 255 - dst.a);
    switch (mode) {
        .overlay, .asis => {
            // asis ignores the source mask at load time, but still honors --alpha.
            if (!fast and src.a == 255) return src;
            return rgba(
                over(dst.r, src.r, dst.a, src.a, fast),
                over(dst.g, src.g, dst.a, src.a, fast),
                over(dst.b, src.b, dst.a, src.a, fast),
                alpha,
            );
        },
        .interpolate => return rgba(
            mix(dst.r, src.r, dst.a),
            mix(dst.g, src.g, dst.a),
            mix(dst.b, src.b, dst.a),
            alpha,
        ),
        else => return composite(method, dst, restore(src)),
    }
}

fn over(d: u32, s: u32, da: u32, sa: u32, fast: bool) u8 {
    // The source already contains its opacity. SSP uses the same 255-sa
    // complement as raw overlay but cannot recover the discarded low byte.
    const weight = if (fast) da + 1 else 256;
    return @intCast(@min(255, (d * (255 - sa) + s * weight) >> 8));
}

fn mix(front: u32, back: u32, a: u32) u8 {
    return @intCast((front * (a + 1) + back * (255 - a)) >> 8);
}

// Internal blends undo the fixed-point scale; final image export instead
// scales by 255/a. They differ by several visible levels at low coverage.
fn restore(p: Pixel) Pixel {
    if (p.a == 255) return p;
    const factor = @as(u32, p.a) + 1;
    return rgba(
        @intCast(@min(255, @as(u32, p.r) * 256 / factor)),
        @intCast(@min(255, @as(u32, p.g) * 256 / factor)),
        @intCast(@min(255, @as(u32, p.b) * 256 / factor)),
        p.a,
    );
}

const RGB = [3]u32;

// SSP's regular methods blend in straight color, then apply coverage to
// the overlap and source-only regions with one final fixed-point shift.
fn composite(method: Method, dst: Pixel, src: Pixel) Pixel {
    if (src.a == 0) return dst;
    const mode = normal[@backingInt(method)];
    const fast = mode != method;
    if (dst.a == 0) return if (fast) dst else premultiply(src);

    const p = restore(dst);
    const d = RGB{ p.r, p.g, p.b };
    const s = RGB{ src.r, src.g, src.b };
    const da: u32 = dst.a;
    const sa: u32 = src.a;
    if (fast) return clipped(mode, d, s, da, sa);

    const alpha = switch (mode) {
        .@"blend-add-glow", .@"blend-color-dodge-glow" => dst.a +| src.a,
        else => dst.a + scale(src.a, 255 - dst.a),
    };
    const both = blend(mode, d, s);
    var result: [3]u8 = undefined;
    inline for (0..3) |k| {
        const inside = d[k] * (255 - sa) + both[k] * (sa + 1);
        const outside = s[k] * (sa + 1);
        const value = (inside * (da + 1) + outside * (255 - da)) >> 16;
        result[k] = @intCast(@min(alpha, value));
    }
    return rgba(result[0], result[1], result[2], alpha);
}

// Fast modes keep destination alpha. Separable modes flatten the source
// onto their neutral color first. Whole-color modes interpolate the result.
fn clipped(mode: Method, d: RGB, s: RGB, da: u32, sa: u32) Pixel {
    const neutral: ?u32 = switch (mode) {
        .@"blend-multiply", .@"blend-darken", .@"blend-color-burn", .@"blend-linear-burn", .@"blend-divide" => 255,
        .@"blend-overlay", .@"blend-soft-light", .@"blend-hard-light", .@"blend-vivid-light", .@"blend-linear-light", .@"blend-pin-light", .@"blend-hard-mix" => 128,
        .@"blend-color", .@"blend-luminosity", .@"blend-hue", .@"blend-saturation", .@"blend-darker-color", .@"blend-lighter-color" => null,
        else => 0,
    };

    var result: [3]u8 = undefined;
    if (neutral) |base| {
        inline for (0..3) |k| {
            const t: u32 = mix(s[k], base, sa);
            // Legacy overlaymultiply/overlayscreen used /256, not /255.
            const value = switch (mode) {
                .@"blend-multiply" => d[k] * t * (da + 1) >> 16,
                .@"blend-screen" => (255 - ((255 - d[k]) * (255 - t) >> 8)) * (da + 1) >> 8,
                else => @min(255, channel(mode, d[k], t)) * (da + 1) >> 8,
            };
            result[k] = @intCast(value);
        }
    } else {
        const both = blend(mode, d, s);
        inline for (0..3) |k| {
            const value = if (both[k] >= d[k])
                d[k] + (both[k] - d[k]) * sa / 255
            else
                d[k] - (d[k] - both[k]) * sa / 255;
            result[k] = @intCast(value * (da + 1) >> 8);
        }
    }
    return rgba(result[0], result[1], result[2], @intCast(da));
}

fn blend(mode: Method, d: RGB, s: RGB) RGB {
    return switch (mode) {
        .@"blend-color" => setLum(s, lum(d)),
        .@"blend-luminosity" => setLum(d, lum(s)),
        .@"blend-hue" => setLum(setSat(s, saturation(d)), lum(d)),
        .@"blend-saturation" => setLum(setSat(d, saturation(s)), lum(d)),
        .@"blend-darker-color" => if (lum(s) < lum(d)) s else d,
        .@"blend-lighter-color" => if (lum(s) > lum(d)) s else d,
        else => .{ channel(mode, d[0], s[0]), channel(mode, d[1], s[1]), channel(mode, d[2], s[2]) },
    };
}

fn lum(c: RGB) u32 {
    return (c[0] * 299 + c[1] * 587 + c[2] * 114) / 1000;
}

fn saturation(c: RGB) u32 {
    return @max(c[0], c[1], c[2]) - @min(c[0], c[1], c[2]);
}

fn setSat(c: RGB, sat: u32) RGB {
    const range = saturation(c);
    if (range == 0) return .{ 0, 0, 0 };
    const lo = @min(c[0], c[1], c[2]);
    var result: RGB = undefined;
    inline for (0..3) |k| result[k] = (c[k] - lo) * sat / range;
    return result;
}

// Bring out-of-gamut colors toward the neutral axis without shifting hue.
fn setLum(c: RGB, target: u32) RGB {
    const center = lum(c);
    const low = center - @min(c[0], c[1], c[2]);
    const high = @max(c[0], c[1], c[2]) - center;
    const numerator: u32 = if (low > target) target else if (high > 255 - target) 255 - target else 1;
    const divisor: u32 = if (low > target) low else if (high > 255 - target) high else 1;
    var result: RGB = undefined;
    inline for (0..3) |k| {
        result[k] = if (c[k] < center)
            target - (center - c[k]) * numerator / divisor
        else
            target + (c[k] - center) * numerator / divisor;
    }
    return result;
}

fn dodge(d: u32, s: u32) u32 {
    if (d == 0) return 0;
    if (s == 255) return 255;
    return d * 255 / (255 - s);
}

fn burn(d: u32, s: u32) u32 {
    return 255 -| dodge(255 - d, 255 - s);
}

fn hardLight(d: u32, s: u32) u32 {
    return if (s < 128) 2 * d * s / 255 else 255 - 2 * (255 - d) * (255 - s) / 255;
}

fn softLight(d: u32, s: u32) u32 {
    if (s < 128) return d - (255 - 2 * s) * d * (255 - d) / (255 * 255);
    const curve: u32 = if (d < 64)
        d * (16 * d * d + 4 * 255 * 255 - 12 * d * 255) / (255 * 255)
    else
        std.math.sqrt(d * 255);
    return d + (2 * s - 255) * (curve - d) / 255;
}

fn channel(mode: Method, d: u32, s: u32) u32 {
    return switch (mode) {
        .@"blend-multiply" => d * s / 255,
        .@"blend-screen" => 255 - (255 - d) * (255 - s) / 255,
        .@"blend-overlay" => hardLight(s, d),
        .@"blend-add" => @min(255, d + s),
        .@"blend-add-glow" => d + s,
        .@"blend-soft-light" => softLight(d, s),
        .@"blend-hard-light" => hardLight(d, s),
        .@"blend-color-dodge" => @min(255, dodge(d, s)),
        .@"blend-color-dodge-glow" => dodge(d, s),
        .@"blend-vivid-light" => if (s < 128) burn(d, 2 * s) else @min(255, dodge(d, 2 * s - 255)),
        .@"blend-linear-light" => @min(255, (d + 2 * s) -| 255),
        .@"blend-pin-light" => if (s < 128) @min(d, 2 * s) else @max(d, 2 * s - 255),
        .@"blend-hard-mix" => if (d + s >= 255) 255 else 0,
        .@"blend-darken" => @min(d, s),
        .@"blend-lighten" => @max(d, s),
        .@"blend-color-burn" => burn(d, s),
        .@"blend-linear-burn" => (d + s) -| 255,
        .@"blend-difference" => @max(d, s) - @min(d, s),
        .@"blend-exclusion" => d + s - 2 * d * s / 255,
        .@"blend-subtract" => d -| s,
        .@"blend-divide" => if (s == 0) 255 else @min(255, d * 255 / s),
        else => unreachable,
    };
}

test "overlay and interpolate use different destination coverage" {
    const dst = rgba(130, 110, 210, 113);
    const src = rgba(233, 171, 119, 144);
    for ([_]Bytes{ "overlay", "add", "bind", "asis" }) |name| {
        try std.testing.expectEqual(rgba(206, 154, 141, 193), apply(try parse(name), dst, src));
    }
    try std.testing.expectEqual(rgba(129, 97, 103, 193), apply(try parse("interpolate"), dst, src));
    try std.testing.expectEqual(rgba(167, 121, 134, 193), apply(try parse("blend-multiply"), dst, src));
}

test "overlay distinguishes a composed animation part from a raw image" {
    // SSP surfaces with the same source bitmap, direct and composed with
    // a transparent second element. Only the direct path can fuse opacity.
    const cases = [_]struct { Pixel, Pixel, Pixel, Pixel }{
        .{ rgba(24, 64, 150, 28), rgba(205, 63, 21, 210), rgba(200, 62, 23, 215), rgba(199, 61, 22, 215) },
        .{ rgba(130, 110, 210, 113), rgba(233, 171, 119, 144), rgba(206, 154, 141, 193), rgba(204, 153, 141, 193) },
        .{ rgba(220, 50, 18, 255), rgba(215, 14, 128, 86), rgba(218, 37, 55, 255), rgba(218, 37, 54, 255) },
        .{ rgba(90, 110, 255, 255), rgba(35, 229, 8, 4), rgba(88, 112, 250, 255), rgba(88, 111, 250, 255) },
    };
    for (cases) |case| {
        const dst = premultiply(case[0]);
        const src = case[1];
        try std.testing.expectEqual(case[2], unpremultiply(applySourceAt(.overlay, dst, src, 0, 0)));
        try std.testing.expectEqual(case[3], unpremultiply(applyPremultipliedAt(.overlay, dst, premultiply(src), 0, 0)));
    }
}

test "SSP keeps intermediate bytes premultiplied across layers" {
    try std.testing.expectEqual(rgba(101, 64, 12, 255), applySourceAt(.overlay, rgba(1, 1, 1, 255), rgba(200, 127, 23, 128), 0, 0));
    const dst = premultiply(rgba(24, 64, 150, 28));
    const src = premultiply(rgba(205, 63, 21, 210));
    try std.testing.expectEqual(rgba(2, 7, 16, 28), dst);
    try std.testing.expectEqual(rgba(18, 63, 145, 28), unpremultiply(dst));
    try std.testing.expectEqual(rgba(0, 4, 0, 4), premultiply(rgba(35, 229, 8, 4)));
    try std.testing.expectEqual(rgba(19, 7, 4, 28), applyPremultipliedAt(try parse("overlay-fast"), dst, src, 0, 0));
    try std.testing.expectEqual(rgba(149, 46, 16, 215), applyPremultipliedAt(.interpolate, dst, src, 0, 0));
    try std.testing.expectEqual(rgba(1, 5, 13, 23), opacity(dst, 210));
    try std.testing.expectEqual(rgba(11, 55, 144, 23), unpremultiply(applyPremultipliedAt(.reduce, dst, src, 0, 0)));
}

test "raw overlay keeps RGB above alpha until export or another blend" {
    const white = premultiply(rgba(255, 255, 255, 32));
    const first = applySourceAt(.overlay, white, rgba(104, 167, 236, 3), 0, 0);
    try std.testing.expectEqual(rgba(33, 34, 35, 34), first);
    try std.testing.expectEqual(rgba(247, 255, 255, 34), unpremultiply(first));
    const next = applySourceAt(.overlay, first, rgba(37, 34, 48, 86), 0, 0);
    try std.testing.expectEqual(rgba(80, 80, 92, 108), unpremultiply(next));
}

test "stacked low-alpha white remains representable through clipped blends" {
    const faint = rgba(255, 255, 255, 1);
    const twice = applySourceAt(.overlay, premultiply(faint), faint, 0, 0);
    const next = applySourceAt(.overlay, twice, rgba(37, 34, 48, 86), 0, 0);
    try std.testing.expectEqual(rgba(38, 35, 50, 86), unpremultiply(next));

    const part = applySourceAt(.overlay, twice, faint, 0, 0);
    const white = rgba(255, 255, 255, 255);
    try std.testing.expectEqual(white, applyPremultipliedAt(.overlay, white, part, 0, 0));
    try std.testing.expectEqual(white, applyPremultipliedAt(.@"overlay-fast", white, part, 0, 0));
    const black = rgba(0, 0, 0, 255);
    try std.testing.expectEqual(rgba(1, 1, 1, 255), applyPremultipliedAt(.@"blend-add-fast", black, part, 0, 0));
    const darkened = applyPremultipliedAt(.@"blend-darken-fast", part, white, 0, 0);
    try std.testing.expectEqual(faint, unpremultiply(darkened));
    try std.testing.expectEqual(rgba(0, 0, 0, 0), unpremultiply(opacity(part, 127)));
}

test "replace clears transparent pixels while reduce multiplies coverage only" {
    const dst = rgba(10, 20, 30, 102);
    const src = rgba(210, 220, 230, 153);
    const clear = rgba(255, 255, 255, 0);
    try std.testing.expectEqual(clear, apply(try parse("replace"), dst, clear));
    try std.testing.expectEqual(src, apply(.replace, dst, src));
    try std.testing.expectEqual(rgba(8, 16, 29, 61), apply(try parse("reduce"), dst, src));
    try std.testing.expectEqual(rgba(0, 0, 0, 0), apply(.reduce, dst, clear));
    try std.testing.expectEqual(dst, apply(.overlay, dst, clear));
}

test "legacy fast names respect partial coverage and do not fill holes" {
    const dst = rgba(130, 110, 210, 113);
    const src = rgba(233, 171, 119, 144);
    for ([_]Bytes{ "overlayfast", "overlay-fast" }) |name| {
        try std.testing.expectEqual(rgba(187, 142, 157, 113), apply(try parse(name), dst, src));
    }
    try std.testing.expectEqual(rgba(119, 85, 144, 113), apply(try parse("overlaymultiply"), dst, src));
    try std.testing.expectEqual(rgba(194, 164, 221, 113), apply(try parse("overlayscreen"), dst, src));
    try std.testing.expectError(error.UnsupportedDrawMethod, parse("blend-dither-fast"));
    try std.testing.expectError(error.UnsupportedDrawMethod, parse("blend-fast"));
}

test "SSP multiply and screen retain the low byte until after alpha mixing" {
    const dst = rgba(60, 210, 130, 255);
    const src = rgba(210, 65, 40, 255);
    try std.testing.expectEqual(rgba(49, 53, 20, 255), apply(try parse("blend-multiply"), dst, src));
    try std.testing.expectEqual(rgba(221, 222, 150, 255), apply(try parse("blend-screen"), dst, src));
    const clear = rgba(0, 0, 0, 0);
    const white = rgba(255, 255, 255, 255);
    const black = rgba(0, 0, 0, 255);
    // Legacy fast methods use a /256 product, not the ordinary /255 blend.
    try std.testing.expectEqual(rgba(254, 254, 254, 255), apply(try parse("blend-multiply-fast"), white, white));
    try std.testing.expectEqual(rgba(1, 1, 1, 255), apply(try parse("blend-screen-fast"), black, black));
    try std.testing.expectEqual(clear, apply(try parse("blend-screen-fast"), clear, src));
    try std.testing.expectEqual(src, apply(try parse("blend-multiply"), clear, src));

    const back = rgba(73, 132, 204, 200);
    const front = rgba(6, 94, 71, 15);
    try std.testing.expectEqual(rgba(66, 125, 192, 203), apply(try parse("blend-multiply"), back, front));
    try std.testing.expectEqual(rgba(70, 133, 202, 203), apply(try parse("blend-screen"), back, front));
    try std.testing.expectEqual(rgba(66, 124, 192, 200), apply(try parse("blend-multiply-fast"), back, front));
    try std.testing.expectEqual(rgba(72, 133, 204, 200), apply(try parse("blend-screen-fast"), back, front));
}

test "color operators blend opaque channels and fast forms stay inside the destination" {
    const dst = rgba(60, 210, 130, 255);
    const src = rgba(210, 65, 40, 255);
    const clear = rgba(10, 50, 100, 0);
    // SSP reference pixels, 0xRRGGBBAA. Opaque, then partial coverage
    // regular and fast. The product modes have separate legacy fixtures.
    const cases = [_]struct { Bytes, u32, u32, u32 }{
        .{ "overlay", 0x62bc2dff, 0xce91aac1, 0xbb7ecd71 },
        .{ "add", 0xffffaaff, 0xd6b6bac1, 0xffcbff71 },
        .{ "add-glow", 0xffffaaff, 0xbc90a0ff, 0xffcbff71 },
        .{ "soft-light", 0x64c057ff, 0xba8caac1, 0x9775cf71 },
        .{ "hard-light", 0xbb6b28ff, 0xce96a6c1, 0xbb87c671 },
        .{ "color-dodge", 0xffff9aff, 0xd6b6bac1, 0xffabff71 },
        .{ "color-dodge-glow", 0xffff9aff, 0xff9cafff, 0xffabff71 },
        .{ "color", 0xff775fff, 0xba8679c1, 0x996c7c71 },
        .{ "luminosity", 0x099f4fff, 0xbe9abac1, 0xa08eea71 },
        .{ "hue", 0xf97963ff, 0xb8867cc1, 0x946c8071 },
        .{ "saturation", 0x30da7fff, 0xab84aec1, 0x806ad671 },
        .{ "vivid-light", 0xaaa700ff, 0xd697aac1, 0xef82cd71 },
        .{ "linear-light", 0xe15500ff, 0xd6a2a5c1, 0xf59bc471 },
        .{ "pin-light", 0xa58250ff, 0xc785abc1, 0x806acf71 },
        .{ "hard-mix", 0xffff00ff, 0xd6b6bac1, 0xffffff71 },
        .{ "darken", 0x3c4128ff, 0xab858dc1, 0x806ab071 },
        .{ "lighten", 0xd2d282ff, 0xce9aabc1, 0x826acf71 },
        .{ "darker-color", 0xd24128ff, 0xab85abc1, 0x806acf71 },
        .{ "lighter-color", 0x3cd282ff, 0xce9a8dc1, 0xbb8e9d71 },
        .{ "color-burn", 0x134f00ff, 0xa76d99c1, 0x7948bb71 },
        .{ "linear-burn", 0x0f1400ff, 0xa3697dc1, 0x733a8071 },
        .{ "difference", 0x96915aff, 0xa37682c1, 0x02098b71 },
        .{ "exclusion", 0xaca882ff, 0xab8e92c1, 0x8079a471 },
        .{ "subtract", 0x00915aff, 0x806182c1, 0x00098b71 },
        .{ "divide", 0x48ffffff, 0xaf96bac1, 0x8582ff71 },
    };
    const back = rgba(130, 110, 210, 113);
    const front = rgba(233, 171, 119, 144);
    inline for (cases) |case| {
        const regular = try parse("blend-" ++ case[0]);
        const fast = try parse("blend-" ++ case[0] ++ "-fast");
        try std.testing.expectEqual(fromHex(case[1]), apply(regular, dst, src));
        try std.testing.expectEqual(fromHex(case[1]), apply(fast, dst, src));
        try std.testing.expectEqual(fromHex(case[2]), apply(regular, back, front));
        try std.testing.expectEqual(fromHex(case[3]), apply(fast, back, front));
        try std.testing.expectEqual(src, apply(regular, clear, src));
        try std.testing.expectEqual(clear, apply(fast, clear, src));
        try std.testing.expectEqual(dst, apply(regular, dst, clear));
    }
}

fn fromHex(value: u32) Pixel {
    return rgba(@truncate(value >> 24), @truncate(value >> 16), @truncate(value >> 8), @truncate(value));
}

test "glow clips after applying source opacity" {
    const dst = rgba(200, 80, 0, 255);
    const src = rgba(200, 200, 200, 51);
    try std.testing.expectEqual(rgba(200, 104, 40, 255), apply(try parse("add"), dst, src));
    try std.testing.expectEqual(rgba(211, 115, 40, 255), apply(try parse("blend-add"), dst, src));
    try std.testing.expectEqual(rgba(240, 120, 40, 255), apply(try parse("blend-add-glow"), dst, src));
    try std.testing.expectEqual(rgba(255, 138, 0, 255), apply(try parse("blend-color-dodge-glow"), dst, src));
}

test "zero divisors and achromatic colors have defined results" {
    const bw = rgba(0, 255, 128, 255);
    const wb = rgba(255, 0, 0, 255);
    const gray = rgba(100, 100, 100, 255);
    try std.testing.expectEqual(rgba(0, 255, 255, 255), apply(try parse("blend-divide"), bw, wb));
    try std.testing.expectEqual(bw, apply(try parse("blend-color-dodge"), bw, wb));
    try std.testing.expectEqual(rgba(0, 255, 0, 255), apply(try parse("blend-color-burn"), bw, wb));
    try std.testing.expectEqual(gray, apply(try parse("blend-saturation"), gray, wb));
    try std.testing.expectEqual(rgba(164, 164, 164, 255), apply(try parse("blend-hue"), bw, gray));
}

test "ordered dither produces an opaque checkerboard over untouched pixels at half coverage" {
    const method = try parse("blend-dither");
    const dst = rgba(10, 20, 30, 80);
    const src = rgba(200, 210, 220, 128);
    for (0..16) |y| {
        for (0..16) |x| {
            const expected = if ((x + y) % 2 == 0) rgba(200, 210, 220, 255) else dst;
            try std.testing.expectEqual(expected, applyAt(method, dst, src, @intCast(x), @intCast(y)));
        }
    }
}
