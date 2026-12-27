const std = @import("std");
const t = @import("../live_types.zig");
const wx = @import("../ui/wx.zig");
const png = @import("../surface/png.zig");
const Assets = @import("../balloon/inline/assets.zig");
const charset = @import("../charset.zig");
const library = @import("../library.zig");
const Bytes = t.Bytes;
const Allocator = std.mem.Allocator;
const Style = wx.c.YasspWxMenuStyle;
const Layer = wx.c.YasspWxMenuLayer;
const eq = std.ascii.eqlIgnoreCase;

const Bitmap = @import("../surface/model.zig").Bitmap;
const layers = .{ "background", "foreground", "sidebar" };

fn channels(comptime key: Bytes) []const Bytes {
    return &.{ key ++ ".r", key ++ ".g", key ++ ".b" };
}

// Only request SHIORI Resource IDs, never descriptor-only keys: an unknown
// GET can be treated as a script event by the SHIORI.
pub const resource_ids: []const t.Bytes = &[_]Bytes{
    "menu.background.bitmap.filename", "menu.foreground.bitmap.filename", "menu.sidebar.bitmap.filename",
} ++ channels("menu.background.font.color") ++ channels("menu.foreground.font.color") ++
    channels("menu.disable.font.color") ++ channels("menu.separator.color") ++ channels("menu.frame.color");

const Source = enum { ghost, shell, shiori };

fn number(text: Bytes, max: u16) ?u16 {
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseUnsigned(u16, text, 10) catch return null;
    return if (n <= max) n else null;
}

fn rgb(text: Bytes) ?i32 {
    const digits = if (text[0] == '#') text[1..] else text;
    if (digits.len == 3 or digits.len == 6) {
        var result: i32 = 0;
        for (digits) |c| {
            const n = std.fmt.charToDigit(c, 16) catch break;
            result = if (digits.len == 3) (result << 8) | (@as(i32, n) * 17) else (result << 4) | n;
        } else return result;
    }
    var buf: [24]u8 = undefined;
    if (text.len > buf.len) return null;
    return named_colors.get(std.ascii.lowerString(&buf, text));
}

// A channel may be supplied by a different descriptor, a SHIORI reply,
// or (for derived colors) the resolved palette. Never invent missing RGB.
const Color = struct {
    values: [3]?u8 = @splat(null),

    fn set(self: *Color, suffix: Bytes, value: Bytes) bool {
        if (suffix.len == 0) {
            const packed_rgb = rgb(value) orelse return false;
            inline for (.{ 16, 8, 0 }, 0..) |shift, i|
                self.values[i] = @intCast((packed_rgb >> shift) & 255);
            return true;
        }
        inline for (.{ ".r", ".g", ".b" }, 0..) |channel, i| {
            if (eq(suffix, channel)) {
                self.values[i] = @intCast(number(value, 255) orelse return false);
                return true;
            }
        }
        return false;
    }

    fn resolve(self: Color, fallback: i32) i32 {
        var result: i32 = 0;
        inline for (.{ 16, 8, 0 }, 0..) |shift, i| {
            const n: i32 = self.values[i] orelse if (fallback < 0) return -1 else (fallback >> shift) & 255;
            result |= n << shift;
        }
        return result;
    }
};

fn disabled(background: Layer) i32 {
    if (background.color < 0 or background.text_color < 0) return -1;
    var result: i32 = 0;
    inline for (.{ 16, 8, 0 }) |shift| {
        const bg = (background.color >> shift) & 255;
        const fg = (background.text_color >> shift) & 255;
        result |= @divTrunc(2 * bg + fg, 3) << shift;
    }
    return result;
}

const Alignment = struct {
    horizontal: c_int = 0,
    bottom: bool = false,
    repeat_x: bool = false,
    repeat_y: bool = false,

    fn parse(text: Bytes, sidebar: bool) ?Alignment {
        var parts = std.mem.splitScalar(u8, text, '+');
        const position = parts.next().?;
        var result: Alignment = .{};
        if (sidebar) {
            if (!eq(position, "top") and !eq(position, "bottom")) return null;
        } else {
            const positions = [_]Bytes{ "lefttop", "centertop", "righttop", "leftbottom", "centerbottom", "rightbottom" };
            for (positions, 0..) |name, i| {
                if (eq(position, name)) {
                    result.horizontal = @intCast(i % 3);
                    break;
                }
            } else return null;
        }
        result.bottom = std.ascii.endsWithIgnoreCase(position, "bottom");
        while (parts.next()) |option| {
            if (eq(option, "repeat-y")) {
                result.repeat_y = true;
            } else if (!sidebar and eq(option, "repeat-x")) {
                result.repeat_x = true;
            } else return null;
        }
        return result;
    }
};

const LayerSpec = struct {
    paths: [3]?Bytes = @splat(null),
    alignment: Alignment = .{},
    color: Color = .{},
    text_color: Color = .{},
};

const Settings = struct {
    background: LayerSpec = .{},
    foreground: LayerSpec = .{},
    sidebar: LayerSpec = .{ .alignment = .{ .bottom = true } },
    separator: Color = .{},
    frame: Color = .{},
    disabled_color: Color = .{},
    font_name: ?Bytes = null,
    sidebar_text: ?Bytes = null,
    sidebar_width: c_int = 0,
    font_height: c_int = 0,
    shiori_style: bool = false,

    fn descriptor(self: *Settings, a: Allocator, files: *Assets, source: Source) !void {
        const text = try charset.text(a, try library.descriptor(files.io, a, files.root));
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            const pair = std.mem.cutScalar(u8, line, ',') orelse continue;
            const key = std.mem.trim(u8, pair[0], " \t");
            if (std.ascii.startsWithIgnoreCase(key, "menu.")) self.set(source, key[5..], pair[1]);
        }
    }

    fn set(self: *Settings, source: Source, key: Bytes, raw: Bytes) void {
        const value = std.mem.trim(u8, raw, " \t\r\n");
        if (value.len == 0 or value.len > 4096) return;
        for (value) |c| if (std.ascii.isControl(c)) return;

        inline for (layers) |name| {
            const prefix = name ++ ".";
            if (std.ascii.startsWithIgnoreCase(key, prefix)) {
                const field = key[prefix.len..];
                const layer = &@field(self, name);
                if (eq(field, "bitmap.filename")) {
                    layer.paths[@backingInt(source)] = value;
                    return;
                }
                if (eq(field, "alignment")) {
                    layer.alignment = Alignment.parse(value, comptime std.mem.eql(u8, name, "sidebar")) orelse return;
                    return;
                }
                if (std.ascii.startsWithIgnoreCase(field, "color")) {
                    _ = layer.color.set(field["color".len..], value);
                    return;
                }
                if (std.ascii.startsWithIgnoreCase(field, "font.color")) {
                    self.setColor(source, &layer.text_color, field["font.color".len..], value);
                    return;
                }
            }
        }
        inline for (.{ "disable.font.color", "separator.color", "frame.color" }, .{ &self.disabled_color, &self.separator, &self.frame }) |prefix, color| {
            if (std.ascii.startsWithIgnoreCase(key, prefix)) {
                self.setColor(source, color, key[prefix.len..], value);
                return;
            }
        }
        if (eq(key, "font.name") and value.len <= 256) {
            self.font_name = value;
        } else if (eq(key, "sidebar.text") and value.len <= 1024) {
            self.sidebar_text = value;
        } else if (eq(key, "font.height")) {
            const n = number(value, 512) orelse return;
            if (n != 0) self.font_height = n;
        } else if (eq(key, "sidebar.width")) {
            self.sidebar_width = number(value, 1024) orelse return;
        }
    }

    fn setColor(self: *Settings, source: Source, color: *Color, suffix: Bytes, value: Bytes) void {
        if (color.set(suffix, value) and source == .shiori and color.resolve(-1) != -1)
            self.shiori_style = true;
    }
};

// Use the same no-follow, Windows-case-folded paths and byte limits as
// inline PNGs. Charge pixels before inflation, including failed decodes.
const Images = struct {
    a: Allocator,
    master: ?Assets,
    shell: ?Assets,
    pixels_left: usize = 8 << 20,
    cache: [3]struct { root: *Assets, path: Bytes, bitmap: Bitmap } = undefined,
    count: usize = 0,

    fn read(self: *Images, root: *Assets, path: Bytes) !Bitmap {
        for (self.cache[0..self.count]) |entry| {
            if (entry.root == root and std.mem.eql(u8, entry.path, path)) return entry.bitmap;
        }
        const bytes = try root.read(self.a, path);
        defer self.a.free(bytes);
        if (bytes.len < @sizeOf(png.Header)) return error.InvalidPng;
        const size = try png.headerSize(bytes[0..@sizeOf(png.Header)]);
        const pixels = size.width * size.height;
        if (size.width > 8192 or size.height > 8192 or pixels > self.pixels_left)
            return error.ImageBudgetExceeded;
        self.pixels_left -= pixels;
        const bitmap = (try png.decode(self.a, bytes)).bitmap;
        self.cache[self.count] = .{ .root = root, .path = path, .bitmap = bitmap };
        self.count += 1;
        return bitmap;
    }

    fn image(self: *Images, files: *?Assets, path: Bytes) error{OutOfMemory}!?Bitmap {
        const root = if (files.*) |*assets| assets else return null;
        return self.read(root, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }

    fn pick(self: *Images, spec: *const LayerSpec, default: Bytes, shiori_style: *bool) !?Bitmap {
        if (spec.paths[@backingInt(Source.shiori)]) |path| {
            if (try self.image(&self.master, path)) |bitmap| {
                shiori_style.* = true;
                return bitmap;
            }
        }
        // Even filenames inherited from the Ghost search the active Shell
        // first (UKADOC Shell override, ファイル名を書く項目).
        const shell = spec.paths[@backingInt(Source.shell)];
        const ghost = spec.paths[@backingInt(Source.ghost)];
        for ([_]?Bytes{ shell, ghost, if (shell == null and ghost == null) default else null }) |candidate| {
            const path = candidate orelse continue;
            if (try self.image(&self.shell, path)) |bitmap| return bitmap;
            if (try self.image(&self.master, path)) |bitmap| return bitmap;
        }
        return null;
    }

    fn layer(self: *Images, spec: *const LayerSpec, default: Bytes, shiori_style: *bool) !Layer {
        const pos = spec.alignment;
        var result: Layer = .{
            .rgba = null,
            .width = 0,
            .height = 0,
            .horizontal = pos.horizontal,
            .bottom = @intFromBool(pos.bottom),
            .repeat_x = @intFromBool(pos.repeat_x),
            .repeat_y = @intFromBool(pos.repeat_y),
            .color = spec.color.resolve(-1),
            .text_color = spec.text_color.resolve(-1),
        };
        if (try self.pick(spec, default, shiori_style)) |bitmap| {
            result.rgba = std.mem.sliceAsBytes(bitmap.pixels).ptr;
            result.width = bitmap.width;
            result.height = bitmap.height;
            // SSP extends the left corner opposite the vertical anchor,
            // not the descriptor fill, into the uncovered part of the menu.
            const edge = bitmap.at(0, if (pos.bottom) 0 else bitmap.height - 1);
            result.color = (@as(i32, edge.r) << 16) | (@as(i32, edge.g) << 8) | edge.b;
        }
        return result;
    }
};

/// The popup arena owns every pointer in the returned native style. Missing
/// or malformed optional resources never prevent showing the standard menu.
pub fn load(io: std.Io, a: Allocator, master: t.Bytes, shell: t.Bytes, resources: []const t.Resource) error{OutOfMemory}!?wx.c.YasspWxMenuStyle {
    var files: Images = .{
        .a = a,
        .master = Assets.open(io, master) catch null,
        .shell = Assets.open(io, shell) catch null,
    };
    defer if (files.master) |*root| root.close();
    defer if (files.shell) |*root| root.close();
    var settings: Settings = .{};
    inline for (.{ &files.master, &files.shell }, .{ Source.ghost, Source.shell }) |ref, source| {
        if (ref.*) |*root| settings.descriptor(a, root, source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    }
    for (resources) |resource| {
        for (resource_ids) |id| {
            if (eq(id, resource.id)) {
                settings.set(.shiori, id["menu.".len..], resource.value);
                break;
            }
        }
    }

    var style: Style = undefined;
    inline for (layers) |name| {
        @field(style, name) = try files.layer(&@field(settings, name), "menu_" ++ name ++ ".png", &settings.shiori_style);
    }
    // UKADOC Shell note-1: an incomplete descriptor-only skin falls back
    // as a unit, including its font, text colors and separator settings.
    const background = style.background.rgba != null;
    const foreground = style.foreground.rgba != null;
    const pair = (background and foreground) or
        (!background and !foreground and style.background.color >= 0 and style.foreground.color >= 0);
    const sidebar_fill = style.sidebar.rgba == null and style.sidebar.color >= 0;
    if (!pair and !sidebar_fill and !settings.shiori_style) return null;

    if (style.sidebar.rgba == null) style.sidebar.color = settings.sidebar.color.resolve(style.foreground.color);
    style.sidebar.text_color = settings.sidebar.text_color.resolve(style.foreground.text_color);
    style.separator_color = settings.separator.resolve(style.background.text_color);
    style.disabled_color = settings.disabled_color.resolve(disabled(style.background));
    style.frame_color = settings.frame.resolve(-1);
    style.font_height = settings.font_height;
    style.sidebar_width = settings.sidebar_width;
    style.font_name = if (settings.font_name) |name| (try a.dupeSentinel(u8, name, 0)).ptr else null;
    style.sidebar_text = null;
    if (style.sidebar.rgba == null) {
        if (settings.sidebar_text) |text| style.sidebar_text = (try a.dupeSentinel(u8, text, 0)).ptr;
    }
    return style;
}

const named_colors = std.StaticStringMap(i32).initComptime(.{
    .{ "aliceblue", 0xf0f8ff },       .{ "antiquewhite", 0xfaebd7 },      .{ "aqua", 0x00ffff },                 .{ "aquamarine", 0x7fffd4 },
    .{ "azure", 0xf0ffff },           .{ "beige", 0xf5f5dc },             .{ "bisque", 0xffe4c4 },               .{ "black", 0x000000 },
    .{ "blanchedalmond", 0xffebcd },  .{ "blue", 0x0000ff },              .{ "blueviolet", 0x8a2be2 },           .{ "brown", 0xa52a2a },
    .{ "burlywood", 0xdeb887 },       .{ "cadetblue", 0x5f9ea0 },         .{ "chartreuse", 0x7fff00 },           .{ "chocolate", 0xd2691e },
    .{ "coral", 0xff7f50 },           .{ "cornflowerblue", 0x6495ed },    .{ "cornsilk", 0xfff8dc },             .{ "crimson", 0xdc143c },
    .{ "cyan", 0x00ffff },            .{ "darkblue", 0x00008b },          .{ "darkcyan", 0x008b8b },             .{ "darkgoldenrod", 0xb8860b },
    .{ "darkgray", 0xa9a9a9 },        .{ "darkgreen", 0x006400 },         .{ "darkgrey", 0xa9a9a9 },             .{ "darkkhaki", 0xbdb76b },
    .{ "darkmagenta", 0x8b008b },     .{ "darkolivegreen", 0x556b2f },    .{ "darkorange", 0xff8c00 },           .{ "darkorchid", 0x9932cc },
    .{ "darkred", 0x8b0000 },         .{ "darksalmon", 0xe9967a },        .{ "darkseagreen", 0x8fbc8f },         .{ "darkslateblue", 0x483d8b },
    .{ "darkslategray", 0x2f4f4f },   .{ "darkslategrey", 0x2f4f4f },     .{ "darkturquoise", 0x00ced1 },        .{ "darkviolet", 0x9400d3 },
    .{ "deeppink", 0xff1493 },        .{ "deepskyblue", 0x00bfff },       .{ "dimgray", 0x696969 },              .{ "dimgrey", 0x696969 },
    .{ "dodgerblue", 0x1e90ff },      .{ "firebrick", 0xb22222 },         .{ "floralwhite", 0xfffaf0 },          .{ "forestgreen", 0x228b22 },
    .{ "fuchsia", 0xff00ff },         .{ "gainsboro", 0xdcdcdc },         .{ "ghostwhite", 0xf8f8ff },           .{ "gold", 0xffd700 },
    .{ "goldenrod", 0xdaa520 },       .{ "gray", 0x808080 },              .{ "green", 0x008000 },                .{ "greenyellow", 0xadff2f },
    .{ "grey", 0x808080 },            .{ "honeydew", 0xf0fff0 },          .{ "hotpink", 0xff69b4 },              .{ "indianred", 0xcd5c5c },
    .{ "indigo", 0x4b0082 },          .{ "ivory", 0xfffff0 },             .{ "khaki", 0xf0e68c },                .{ "lavender", 0xe6e6fa },
    .{ "lavenderblush", 0xfff0f5 },   .{ "lawngreen", 0x7cfc00 },         .{ "lemonchiffon", 0xfffacd },         .{ "lightblue", 0xadd8e6 },
    .{ "lightcoral", 0xf08080 },      .{ "lightcyan", 0xe0ffff },         .{ "lightgoldenrodyellow", 0xfafad2 }, .{ "lightgray", 0xd3d3d3 },
    .{ "lightgreen", 0x90ee90 },      .{ "lightgrey", 0xd3d3d3 },         .{ "lightpink", 0xffb6c1 },            .{ "lightsalmon", 0xffa07a },
    .{ "lightseagreen", 0x20b2aa },   .{ "lightskyblue", 0x87cefa },      .{ "lightslategray", 0x778899 },       .{ "lightslategrey", 0x778899 },
    .{ "lightsteelblue", 0xb0c4de },  .{ "lightyellow", 0xffffe0 },       .{ "lime", 0x00ff00 },                 .{ "limegreen", 0x32cd32 },
    .{ "linen", 0xfaf0e6 },           .{ "magenta", 0xff00ff },           .{ "maroon", 0x800000 },               .{ "mediumaquamarine", 0x66cdaa },
    .{ "mediumblue", 0x0000cd },      .{ "mediumorchid", 0xba55d3 },      .{ "mediumpurple", 0x9370db },         .{ "mediumseagreen", 0x3cb371 },
    .{ "mediumslateblue", 0x7b68ee }, .{ "mediumspringgreen", 0x00fa9a }, .{ "mediumturquoise", 0x48d1cc },      .{ "mediumvioletred", 0xc71585 },
    .{ "midnightblue", 0x191970 },    .{ "mintcream", 0xf5fffa },         .{ "mistyrose", 0xffe4e1 },            .{ "moccasin", 0xffe4b5 },
    .{ "navajowhite", 0xffdead },     .{ "navy", 0x000080 },              .{ "oldlace", 0xfdf5e6 },              .{ "olive", 0x808000 },
    .{ "olivedrab", 0x6b8e23 },       .{ "orange", 0xffa500 },            .{ "orangered", 0xff4500 },            .{ "orchid", 0xda70d6 },
    .{ "palegoldenrod", 0xeee8aa },   .{ "palegreen", 0x98fb98 },         .{ "paleturquoise", 0xafeeee },        .{ "palevioletred", 0xdb7093 },
    .{ "papayawhip", 0xffefd5 },      .{ "peachpuff", 0xffdab9 },         .{ "peru", 0xcd853f },                 .{ "pink", 0xffc0cb },
    .{ "plum", 0xdda0dd },            .{ "powderblue", 0xb0e0e6 },        .{ "purple", 0x800080 },               .{ "rebeccapurple", 0x663399 },
    .{ "red", 0xff0000 },             .{ "rosybrown", 0xbc8f8f },         .{ "royalblue", 0x4169e1 },            .{ "saddlebrown", 0x8b4513 },
    .{ "salmon", 0xfa8072 },          .{ "sandybrown", 0xf4a460 },        .{ "seagreen", 0x2e8b57 },             .{ "seashell", 0xfff5ee },
    .{ "sienna", 0xa0522d },          .{ "silver", 0xc0c0c0 },            .{ "skyblue", 0x87ceeb },              .{ "slateblue", 0x6a5acd },
    .{ "slategray", 0x708090 },       .{ "slategrey", 0x708090 },         .{ "snow", 0xfffafa },                 .{ "springgreen", 0x00ff7f },
    .{ "steelblue", 0x4682b4 },       .{ "tan", 0xd2b48c },               .{ "teal", 0x008080 },                 .{ "thistle", 0xd8bfd8 },
    .{ "tomato", 0xff6347 },          .{ "turquoise", 0x40e0d0 },         .{ "violet", 0xee82ee },               .{ "wheat", 0xf5deb3 },
    .{ "white", 0xffffff },           .{ "whitesmoke", 0xf5f5f5 },        .{ "yellow", 0xffff00 },               .{ "yellowgreen", 0x9acd32 },
});

const testing = std.testing;

fn swatch(a: Allocator, red: u8) !Bytes {
    var pixels = [_]@import("../surface/model.zig").Pixel{
        .{ .r = red, .g = 2, .b = 3, .a = 127 },
        .{ .r = 4, .g = 5, .b = 6, .a = 255 },
    };
    return png.encode(a, .{ .width = 1, .height = 2, .pixels = &pixels });
}

test "menu skin: lone artwork, incomplete palettes and bad SHIORI paths keep the native popup" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try testing.expect(try load(io, a, "", "", &.{}) == null);
    try tmp.dir.createDirPath(io, "master");
    const master = try tmp.dir.realPathFileAlloc(io, "master", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "master/descript.txt", .data =
        \\menu.background.color,#abc
        \\menu.foreground.color,#notrgb
        \\menu.background.font.color.r,19
        \\menu.font.name,Example
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.png", .data = try swatch(a, 22) });
    try tmp.dir.writeFile(io, .{ .sub_path = "master/menu_background.png", .data = try swatch(a, 33) });
    try tmp.dir.writeFile(io, .{ .sub_path = "master/menu_foreground.png", .data = "bad PNG" });
    try testing.expect(try load(io, a, master, "", &.{
        .{ .id = "menu.foreground.bitmap.filename", .value = "..\\outside.png" },
        .{ .id = "menu.sidebar.bitmap.filename", .value = try tmp.dir.realPathFileAlloc(io, "outside.png", a) },
        .{ .id = "menu.frame.color.r", .value = "256" },
        .{ .id = "closebutton.caption", .value = "Close" },
    }) == null);
}

test "menu skin: implicit PNG pair preserves straight alpha and supplies the uncovered edge color" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "menu_background.png", .data = try swatch(a, 11) });
    try tmp.dir.writeFile(io, .{ .sub_path = "MENU_FOREGROUND.PNG", .data = try swatch(a, 12) });
    try tmp.dir.writeFile(io, .{ .sub_path = "menu_sidebar.png", .data = try swatch(a, 13) });
    const style = (try load(io, a, "", try tmp.dir.realPathFileAlloc(io, ".", a), &.{})).?;
    try testing.expectEqual(1, style.background.width);
    try testing.expectEqual(2, style.background.height);
    try testing.expectEqualSlices(u8, &.{ 11, 2, 3, 127, 4, 5, 6, 255 }, style.background.rgba[0..8]);
    try testing.expectEqual(0x040506, style.background.color);
    try testing.expectEqual(12, style.foreground.rgba[0]);
    try testing.expectEqual(0x0d0203, style.sidebar.color);
    try testing.expectEqual(1, style.sidebar.bottom);
}

test "menu skin: descriptor images search Shell first, SHIORI uses master, and alignment overlays independently" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "master/art");
    try tmp.dir.createDirPath(io, "shell/Art");
    const master = try tmp.dir.realPathFileAlloc(io, "master", a);
    const shell = try tmp.dir.realPathFileAlloc(io, "shell", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "master/descript.txt", .data =
        \\menu.background.bitmap.filename,art\tile.png
        \\menu.foreground.bitmap.filename,old.png
        \\menu.foreground.alignment,centertop+repeat-y
        \\menu.sidebar.text,Hidden by the image
        \\menu.sidebar.bitmap.filename,art\tile.png
        \\menu.sidebar.alignment,top+repeat-y
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/descript.txt", .data =
        \\menu.background.alignment,rightbottom+repeat-x+repeat-y
        \\menu.foreground.bitmap.filename,selected.png
        \\menu.foreground.alignment,invalid
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/Art/Tile.PNG", .data = try swatch(a, 21) });
    try tmp.dir.writeFile(io, .{ .sub_path = "master/art/tile.png", .data = try swatch(a, 22) });
    try tmp.dir.writeFile(io, .{ .sub_path = "master/selected.png", .data = try swatch(a, 23) });
    const style = (try load(io, a, master, shell, &.{
        .{ .id = "menu.background.bitmap.filename", .value = " .\\art\\tile.png " },
        .{ .id = "menu.foreground.bitmap.filename", .value = "missing.png" },
    })).?;
    try testing.expectEqual(22, style.background.rgba[0]);
    try testing.expectEqual(0x160203, style.background.color);
    try testing.expectEqual(2, style.background.horizontal);
    try testing.expectEqual(1, style.background.bottom);
    try testing.expectEqual(1, style.background.repeat_x);
    try testing.expectEqual(1, style.background.repeat_y);
    try testing.expectEqual(23, style.foreground.rgba[0]);
    try testing.expectEqual(1, style.foreground.horizontal);
    try testing.expectEqual(1, style.foreground.repeat_y);
    try testing.expectEqual(21, style.sidebar.rgba[0]);
    try testing.expectEqual(0, style.sidebar.bottom);
    try testing.expectEqual(1, style.sidebar.repeat_y);
    try testing.expect(style.sidebar_text == null);
}

test "menu skin: color-only menu merges channels, decodes legacy text and rejects malformed overrides" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "master");
    try tmp.dir.createDirPath(io, "shell");
    try tmp.dir.writeFile(io, .{ .sub_path = "master/descript.txt", .data = "charset,Shift_JIS\r\nmenu.sidebar.text,\x82\xa0\r\n" ++
        \\menu.background.color,#123
        \\menu.foreground.color,navy
        \\menu.background.font.color.r,1
        \\menu.background.font.color.g,2
        \\menu.background.font.color.b,3
        \\menu.foreground.font.color,ffffff
        \\menu.font.name,Example Sans
        \\menu.font.height,16
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/DESCRIPT.TXT", .data = "menu.font.name,invalid\x00name\n" ++
        \\menu.font.height,9999999
        \\menu.background.font.color.g, 17
        \\menu.background.color.b,255
        \\menu.sidebar.width,28
    });
    const master = try tmp.dir.realPathFileAlloc(io, "master", a);
    const shell = try tmp.dir.realPathFileAlloc(io, "shell", a);
    const style = (try load(io, a, master, shell, &.{
        .{ .id = "menu.background.font.color.r", .value = " 34 " },
        .{ .id = "menu.background.font.color.b", .value = "-1" },
    })).?;
    try testing.expectEqual(0x1122ff, style.background.color);
    try testing.expectEqual(0x221103, style.background.text_color);
    try testing.expectEqual(0x221103, style.separator_color);
    try testing.expectEqual(0x161cab, style.disabled_color);
    try testing.expectEqual(0x000080, style.foreground.color);
    try testing.expectEqual(0x000080, style.sidebar.color);
    try testing.expectEqual(0xffffff, style.sidebar.text_color);
    try testing.expectEqualStrings("あ", std.mem.span(style.sidebar_text));
    try testing.expectEqualStrings("Example Sans", std.mem.span(style.font_name));
    try testing.expectEqual(16, style.font_height);
    try testing.expectEqual(28, style.sidebar_width);
}

test "menu skin: explicit sidebar fill or SHIORI menu resources can style a popup without a PNG pair" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "menu.sidebar.color,#fc0\nmenu.sidebar.width,18" });
    const style = (try load(io, a, "", try tmp.dir.realPathFileAlloc(io, ".", a), &.{})).?;
    try testing.expectEqual(0xffcc00, style.sidebar.color);
    try testing.expectEqual(18, style.sidebar_width);
    const only_shiori = (try load(io, a, "", "", &.{
        .{ .id = "menu.frame.color.r", .value = "64" },
        .{ .id = "menu.frame.color.g", .value = "32" },
        .{ .id = "menu.frame.color.b", .value = "16" },
    })).?;
    try testing.expectEqual(0x402010, only_shiori.frame_color);
    try testing.expectEqual(-1, only_shiori.foreground.color);
}
