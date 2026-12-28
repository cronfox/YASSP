const std = @import("std");
const m = @import("model.zig");
const sm = @import("../surface/model.zig");
const boolean = @import("descriptor.zig").boolean;
const Bytes = m.Bytes;
const eq = std.ascii.eqlIgnoreCase;

/// Explicit channels merge across files, not across color groups. The first
/// component in a derived color replaces its entire inherited RGB triple.
fn readColor(f: *const m.Fields, comptime key: Bytes, channels: m.Color, inherited: ?m.Color) ?m.Color {
    var result = channels;
    var present = false;
    inline for (.{ "r", "g", "b" }) |channel| {
        if (f.get(key ++ "." ++ channel)) |raw| {
            if (eq(raw, "none")) return null;
            @field(result, channel) = std.fmt.parseUnsigned(u8, raw, 10) catch 0;
            present = true;
        }
    }
    return if (present) result else inherited;
}

fn color(f: *const m.Fields, comptime key: Bytes) ?m.Color {
    return readColor(f, key, .{}, null);
}

fn fixedColor(f: *const m.Fields, comptime key: Bytes, channels: m.Color) m.Color {
    return readColor(f, key, channels, null) orelse channels;
}

fn mixTwoToOne(primary: m.Color, secondary: m.Color) m.Color {
    var result: m.Color = undefined;
    inline for (.{ "r", "g", "b" }) |c| {
        @field(result, c) = @intCast((2 * @as(u16, @field(primary, c)) + @field(secondary, c)) / 3);
    }
    return result;
}

fn hintColor(text: m.Color, background: m.Color) m.Color {
    // UKADOC describes a lighter, desaturated blend but specifies no ratio.
    var result: m.Color = undefined;
    inline for (.{ "r", "g", "b" }) |c| {
        @field(result, c) = @intCast((@as(u16, @field(text, c)) + @field(background, c)) / 2);
    }
    const gray = (@as(u16, result.r) + result.g + result.b) / 3;
    inline for (.{ "r", "g", "b" }) |c| {
        @field(result, c) = @intCast((gray + @field(result, c)) / 2);
    }
    return result;
}

fn height(raw: ?Bytes, fallback: u16) !u16 {
    const value = std.fmt.parseUnsigned(u16, raw orelse return fallback, 10) catch return error.InvalidFontHeight;
    if (value == 0 or value > 512) return error.InvalidFontHeight;
    return value;
}

fn setShadow(f: *const m.Fields, comptime key: Bytes, font: *m.Font) void {
    font.shadow = readColor(f, key ++ ".shadowcolor", .{}, font.shadow);
    if (f.get(key ++ ".shadowstyle")) |style| {
        if (eq(style, "outline")) font.shadow_style = .outline;
        if (eq(style, "offset")) font.shadow_style = .offset;
    }
}

fn fullFont(f: *const m.Fields, comptime key: Bytes, fallback: m.Font) !m.Font {
    var font = fallback;
    font.name = f.get(key ++ ".name") orelse font.name;
    font.height = try height(f.get(key ++ ".height"), font.height);
    inline for (.{ "bold", "italic", "underline", "strike", "outline" }) |flag| {
        @field(font, flag) = boolean(f.get(key ++ "." ++ flag), @field(font, flag));
    }
    setShadow(f, key, &font);
    return font;
}

fn bodyFont(f: *const m.Fields) !m.Font {
    return fullFont(f, "font", .{ .color = color(f, "font.color") orelse .{} });
}

fn marker(f: *const m.Fields, comptime key: Bytes, font: m.Font, blend: Bytes, default_style: Bytes) m.Decoration {
    const style = f.get(key ++ ".style") orelse default_style;
    const both = eq(style, "square+underline");
    var result: m.Decoration = .{
        .font = font,
        .blend = blend,
        .square = both or eq(style, "square"),
        .underline = both or eq(style, "underline"),
    };
    setShadow(f, key ++ ".font", &result.font);
    return result;
}

fn labels(f: *const m.Fields, s: *m.Styles) void {
    const body = s.body;
    const cursor_blend = f.get("cursor.blendmethod") orelse "notmaskpen";
    const cursor_color = color(f, "cursor.font.color");
    s.selected = marker(f, "cursor", body, cursor_blend, "square");
    s.selected.font.color = cursor_color orelse body.color;
    s.selected.brush = fixedColor(f, "cursor.brush.color", .{ .r = 127, .g = 127 });
    s.selected.pen = color(f, "cursor.pen.color") orelse cursor_color orelse s.selected.brush;

    s.choice = marker(f, "cursor.notselect", body, cursor_blend, "none");
    s.choice.font.color = color(f, "cursor.notselect.font.color") orelse body.color;
    s.choice.pen = color(f, "cursor.notselect.pen.color") orelse body.color;
    s.choice.brush = color(f, "cursor.notselect.brush.color") orelse body.color;

    const anchor_blend = f.get("anchor.blendmethod") orelse "none";
    const anchor_color = color(f, "anchor.font.color");
    const anchor_pen = color(f, "anchor.pen.color");
    s.hovered = marker(f, "anchor", body, anchor_blend, "underline");
    s.hovered.font.color = anchor_color orelse body.color;
    s.hovered.pen = anchor_pen orelse anchor_color orelse s.selected.pen;
    s.hovered.brush = color(f, "anchor.brush.color") orelse body.color;

    s.anchor = marker(f, "anchor.notselect", s.hovered.font, anchor_blend, "none");
    s.anchor.font.color = color(f, "anchor.notselect.font.color") orelse s.hovered.font.color;
    s.anchor.pen = color(f, "anchor.notselect.pen.color") orelse anchor_pen orelse s.anchor.font.color;
    s.anchor.brush = color(f, "anchor.notselect.brush.color") orelse s.hovered.brush;

    s.visited = marker(f, "anchor.visited", body, anchor_blend, "none");
    s.visited.font.color = color(f, "anchor.visited.font.color") orelse mixTwoToOne(anchor_color orelse .{}, body.color);
    s.visited.pen = color(f, "anchor.visited.pen.color") orelse s.visited.font.color;
    s.visited.brush = color(f, "anchor.visited.brush.color") orelse body.color;
}

pub const LinkStyle = struct {
    decoration: m.Decoration,
    explicit_ink: bool = false,
    script_marker: bool = false,
};

/// A hover takes precedence over visited, but does not clear it. Resolve
/// symbolic references against the original Balloon, not other overrides.
pub fn linkStyle(theme: *const m.Styles, label: m.Label, selected: bool, palette: ?*const @import("../sakura/link_style.zig").Palette) LinkStyle {
    var result: LinkStyle = .{ .decoration = switch (label.kind) {
        .choice => if (selected) theme.selected else theme.choice,
        .anchor => if (selected) theme.hovered else theme.anchor,
        .visited => if (selected) theme.hovered else theme.visited,
    } };
    const p = palette orelse return result;
    const marker_style = switch (label.kind) {
        .choice => if (selected) &p.cursor else &p.cursornotselect,
        .anchor => if (selected) &p.anchor else &p.anchornotselect,
        .visited => if (selected) &p.anchor else &p.anchorvisited,
    };
    const d = &result.decoration;
    const inherited_square = d.square;
    if (marker_style.shape != .default) {
        const both = marker_style.shape == .@"square+underline";
        d.square = both or marker_style.shape == .square;
        d.underline = both or marker_style.shape == .underline;
        if (!d.square) d.font.color = d.unboxed_ink orelse d.font.color;
    }
    if (marker_style.brush != .default) d.brush = marker_style.brush.resolve(theme);
    if (marker_style.pen != .default) d.pen = marker_style.pen.resolve(theme);
    const ink = if (label.kind != .choice and marker_style.ink == .default) p.anchor_ink else marker_style.ink;
    if (ink != .default) {
        result.explicit_ink = true;
        d.font.color = ink.resolve(theme);
    }
    // Script *method applies only to rectangles. A script choosing a
    // plain underline uses its pen, not the previous rectangle's brush ROP.
    if (d.square) {
        if (marker_style.method) |method| d.blend = method;
    } else if (marker_style.shape != .default) d.blend = "none";
    // A frame-only change does not change how the inherited brush blends.
    result.script_marker = result.explicit_ink or marker_style.method != null or marker_style.brush != .default or
        (d.square and !inherited_square);
    return result;
}

// UKADOC specifies the main color but not a sampling algorithm. Count visible
// RGB triples (not alpha variants), breaking ties by the lowest RGB value.
noinline fn dominant(image: sm.Bitmap) ?m.Color {
    var samples: [4096]u32 = undefined;
    const stride = (image.pixels.len + samples.len - 1) / samples.len;
    var count: usize = 0;
    var start: usize = 0;
    var phase: u16 = 0;
    while (start < image.pixels.len) : (start += stride) {
        // For large artwork, vary the offset within each interval by the
        // golden ratio so periodic borders or stripes don't dominate.
        const width = @min(stride, image.pixels.len - start);
        const pixel = image.pixels[start + ((width * phase) >> 16)];
        phase +%= 40503;
        if (pixel.a == 0) continue;
        samples[count] = (@as(u32, pixel.r) << 16) | (@as(u32, pixel.g) << 8) | pixel.b;
        count += 1;
    }
    if (count == 0) return null;

    std.mem.sort(u32, samples[0..count], {}, std.sort.asc(u32));
    var best = samples[0];
    var longest: usize = 1;
    var first: usize = 0;
    for (samples[0..count], 0..) |rgb, i| {
        if (rgb != samples[first]) first = i;
        if (i + 1 - first > longest) {
            best = rgb;
            longest = i + 1 - first;
        }
    }
    return .{ .r = @truncate(best >> 16), .g = @truncate(best >> 8), .b = @truncate(best) };
}

/// Without artwork, use a uniform background for all image-derived colors.
pub fn resolve(fields: *const m.Fields, background: m.Color) !m.Styles {
    return resolveColors(fields, background, null);
}

/// Sample before painting. Only request disabled ink when the text uses it.
pub fn resolveImage(fields: *const m.Fields, image: sm.Bitmap, disabled_used: bool) !m.Styles {
    const center = image.at(image.width / 2, image.height / 2);
    return resolveColors(fields, .{ .r = center.r, .g = center.g, .b = center.b }, if (disabled_used) image else null);
}

fn resolveColors(fields: *const m.Fields, center: m.Color, artwork: ?sm.Bitmap) !m.Styles {
    // Some defaults are captured when descript.txt is read, before the
    // per-image file changes the body font.
    const global = try bodyFont(&.{ .base = fields.base });
    var s: m.Styles = .{};
    s.body = if (fields.local.count() == 0) global else try bodyFont(fields);
    var disabled = global;
    disabled.color = color(fields, "disable.font.color") orelse blk: {
        const paper = if (artwork) |image| dominant(image) orelse s.body.color else center;
        break :blk mixTwoToOne(paper, s.body.color);
    };
    disabled.shadow = s.body.shadow;
    s.disabled = try fullFont(fields, "disable.font", disabled);

    s.sender = .{
        .name = fields.get("sstpmessage.font.name") orelse global.name,
        .height = try height(fields.get("sstpmessage.font.height"), 10),
        .color = fixedColor(fields, "sstpmessage.font.color", .{ .r = 192, .g = 192, .b = 192 }),
    };
    s.number = .{
        .name = fields.get("number.font.name") orelse global.name,
        .height = try height(fields.get("number.font.height"), 10),
        .color = color(fields, "number.font.color") orelse global.color,
    };
    s.box = .{
        .name = fields.get("communicatebox.font.name") orelse global.name,
        .color = color(fields, "communicatebox.font.color") orelse global.color,
    };
    s.box_background = color(fields, "communicatebox.background.color") orelse center;
    s.placeholder = color(fields, "communicatebox.placeholder.color") orelse hintColor(s.box.color, s.box_background);
    labels(fields, &s);
    return s;
}

const testing = std.testing;

test "image overrides change active text but not descriptor-time font defaults" {
    const a = testing.allocator;
    var f: m.Fields = .{};
    defer f.base.deinit(a);
    defer f.local.deinit(a);
    try f.base.put(a, "font.name", "明朝,Serif");
    try f.base.put(a, "font.height", "21");
    try f.base.put(a, "font.bold", "1");
    try f.base.put(a, "font.color.r", "21");
    try f.base.put(a, "font.color.b", "66");
    try f.local.put(a, "font.name", "Gothic");
    try f.local.put(a, "font.height", "31");
    try f.local.put(a, "font.bold", "0");
    try f.local.put(a, "font.color.r", "90");
    try f.local.put(a, "disable.font.italic", "1");
    try f.local.put(a, "sstpmessage.font.height", "13");
    const s = try resolve(&f, .{ .r = 255, .g = 120, .b = 15 });
    try testing.expectEqualStrings("Gothic", s.body.name);
    try testing.expectEqual(31, s.body.height);
    try testing.expect(!s.body.bold);
    try testing.expectEqual(m.Color{ .r = 90, .b = 66 }, s.body.color);
    try testing.expectEqual(21, s.disabled.height);
    try testing.expect(s.disabled.bold and s.disabled.italic);
    try testing.expectEqual(m.Color{ .r = 200, .g = 80, .b = 32 }, s.disabled.color);
    for ([_]m.Font{ s.disabled, s.sender, s.number, s.box }) |font| {
        try testing.expectEqualStrings("明朝,Serif", font.name);
    }
    try testing.expectEqual(m.Color{ .r = 21, .b = 66 }, s.number.color);
    try testing.expectEqual(m.Color{ .r = 21, .b = 66 }, s.box.color);
    try testing.expectEqual(13, s.sender.height);
    try testing.expectEqual(m.Color{ .r = 192, .g = 192, .b = 192 }, s.sender.color);
}

test "a new RGB group starts at zero but per-image components retain explicit global channels" {
    const a = testing.allocator;
    var f: m.Fields = .{};
    defer f.base.deinit(a);
    defer f.local.deinit(a);
    try f.base.put(a, "font.color.r", "75");
    try f.base.put(a, "font.color.g", "60");
    try f.base.put(a, "cursor.font.color.g", "112");
    try f.local.put(a, "cursor.font.color.b", "98");
    try f.local.put(a, "cursor.notselect.font.color.b", "1");
    try f.local.put(a, "cursor.notselect.style", "square+underline");
    try f.local.put(a, "cursor.blendmethod", "none");
    try f.local.put(a, "number.font.color.b", "1");
    const s = try resolve(&f, .{});
    try testing.expectEqual(m.Color{ .g = 112, .b = 98 }, s.selected.font.color);
    try testing.expectEqual(m.Color{ .g = 112, .b = 98 }, s.selected.pen);
    try testing.expectEqualStrings("none", s.selected.blend);
    try testing.expect(s.selected.square and !s.selected.underline);
    try testing.expect(s.choice.square and s.choice.underline);
    try testing.expectEqual(m.Color{ .b = 1 }, s.choice.font.color);
    try testing.expectEqual(m.Color{ .r = 75, .g = 60 }, s.choice.pen);
    try testing.expectEqual(m.Color{ .b = 1 }, s.number.color);
    try testing.expectEqual(m.Color{ .r = 25, .g = 20 }, s.visited.font.color);
}

test "fixed RGB defaults survive overrides to other channels and feed the pen cascade" {
    const a = testing.allocator;
    var f: m.Fields = .{};
    defer f.local.deinit(a);
    try f.local.put(a, "cursor.brush.color.g", "171");
    try f.local.put(a, "sstpmessage.font.color.b", "0");
    try f.local.put(a, "font.color.b", "60");
    const s = try resolve(&f, .{});
    try testing.expectEqual(m.Color{ .r = 192, .g = 192 }, s.sender.color);
    try testing.expectEqual(m.Color{ .r = 127, .g = 171 }, s.selected.pen);
    try testing.expectEqual(m.Color{ .r = 127, .g = 171 }, s.hovered.pen);
    try testing.expectEqual(m.Color{ .b = 60 }, s.anchor.pen);
    try testing.expectEqualStrings("notmaskpen", s.selected.blend);
}

test "inactive anchor follows explicit hover settings while visited uses mixed color and body shadow" {
    const a = testing.allocator;
    var f: m.Fields = .{};
    defer f.base.deinit(a);
    defer f.local.deinit(a);
    try f.base.put(a, "font.color.g", "42");
    try f.base.put(a, "font.shadowcolor.b", "19");
    try f.base.put(a, "anchor.font.shadowstyle", "outline");
    try f.base.put(a, "anchor.font.shadowcolor.r", "239");
    try f.base.put(a, "anchor.font.color.b", "201");
    try f.base.put(a, "anchor.pen.color.g", "73");
    try f.local.put(a, "anchor.notselect.style", "underline");
    try f.local.put(a, "anchor.visited.style", "square");
    try f.local.put(a, "disable.font.shadowcolor.b", "none");
    const s = try resolve(&f, .{});
    try testing.expect(s.disabled.shadow == null);
    try testing.expect(s.hovered.underline and s.anchor.underline and s.visited.square);
    try testing.expectEqual(m.Color{ .r = 239 }, s.anchor.font.shadow.?);
    try testing.expectEqual(.outline, s.anchor.font.shadow_style);
    try testing.expectEqual(m.Color{ .b = 201 }, s.anchor.font.color);
    try testing.expectEqual(m.Color{ .g = 73 }, s.anchor.pen);
    try testing.expectEqual(m.Color{ .b = 19 }, s.visited.font.shadow.?);
    try testing.expectEqual(m.Color{ .g = 14, .b = 134 }, s.visited.font.color);
    try testing.expectEqual(m.Color{ .g = 14, .b = 134 }, s.visited.pen);
}

test "disabled ink uses dominant visible RGB while input keeps the image center" {
    const Pixel = sm.Pixel;
    const hidden = Pixel{ .r = 255, .g = 255, .b = 255, .a = 0 };
    const paper = Pixel{ .r = 153, .g = 36, .b = 90, .a = 255 };
    const edge = Pixel{ .r = 153, .g = 36, .b = 90, .a = 128 };
    const accent = Pixel{ .r = 91, .g = 47, .b = 255, .a = 255 };
    var pixels = [_]Pixel{ hidden, accent, hidden, edge, accent, paper, hidden, paper, hidden };
    const image = sm.Bitmap{ .width = 3, .height = 3, .pixels = &pixels };
    const a = testing.allocator;
    var fields: m.Fields = .{};
    defer fields.local.deinit(a);
    try fields.local.put(a, "font.color.r", "30");
    const s = try resolveImage(&fields, image, true);
    try testing.expectEqual(m.Color{ .r = 112, .g = 24, .b = 60 }, s.disabled.color);
    try testing.expectEqual(m.Color{ .r = 91, .g = 47, .b = 255 }, s.box_background);

    try fields.local.put(a, "disable.font.color.g", "15");
    try testing.expectEqual(m.Color{ .g = 15 }, (try resolveImage(&fields, image, true)).disabled.color);
}

test "disabled ink follows the paper rather than a repeating narrow stripe" {
    const Pixel = sm.Pixel;
    var pixels: [128 * 128]Pixel = @splat(.{ .r = 240, .g = 150, .b = 90, .a = 255 });
    for (&pixels, 0..) |*pixel, i| {
        if (i % 4 == 0) pixel.* = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    }
    const s = try resolveImage(&.{}, .{ .width = 128, .height = 128, .pixels = &pixels }, true);
    try testing.expectEqual(m.Color{ .r = 160, .g = 100, .b = 60 }, s.disabled.color);
}

test "disabled ink ignores hidden RGB on a fully transparent image" {
    var pixels = [_]sm.Pixel{.{ .r = 255, .g = 255, .b = 255, .a = 0 }};
    const s = try resolveImage(&.{}, .{ .width = 1, .height = 1, .pixels = &pixels }, true);
    try testing.expectEqual(s.body.color, s.disabled.color);
}

test "input uses sampled background unless explicit colors replace its derived palette" {
    const a = testing.allocator;
    var f: m.Fields = .{};
    defer f.base.deinit(a);
    defer f.local.deinit(a);
    try f.base.put(a, "communicatebox.font.name", "Mono");
    const center: m.Color = .{ .r = 80, .g = 80, .b = 80 };
    const sampled = try resolve(&f, center);
    try testing.expectEqual(center, sampled.box_background);
    try testing.expectEqual(m.Color{ .r = 40, .g = 40, .b = 40 }, sampled.placeholder);
    try f.base.put(a, "communicatebox.placeholder.color.r", "103");
    try f.local.put(a, "communicatebox.placeholder.color.g", "47");
    try f.local.put(a, "communicatebox.background.color.b", "223");
    const explicit = try resolve(&f, center);
    try testing.expectEqualStrings("Mono", explicit.box.name);
    try testing.expectEqual(m.Color{ .b = 223 }, explicit.box_background);
    try testing.expectEqual(m.Color{ .r = 103, .g = 47 }, explicit.placeholder);
}

test "untrusted font heights cannot exceed rasterizer bounds" {
    const a = testing.allocator;
    var f: m.Fields = .{};
    defer f.local.deinit(a);
    try f.local.put(a, "font.height", "512");
    try testing.expectEqual(512, (try resolve(&f, .{})).body.height);
    try f.local.put(a, "number.font.height", "513");
    try testing.expectError(error.InvalidFontHeight, resolve(&f, .{}));
    try f.local.put(a, "number.font.height", "0");
    try testing.expectError(error.InvalidFontHeight, resolve(&f, .{}));
}
