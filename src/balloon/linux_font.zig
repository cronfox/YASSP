const std = @import("std");
const m = @import("model.zig");
const Allocator = std.mem.Allocator;
const Bytes = m.Bytes;

const FontMap = opaque {};
const Context = opaque {};
const Layout = opaque {};
const Description = opaque {};
const Metrics = opaque {};
const Language = opaque {};
const Attributes = opaque {};
const Attribute = opaque {};
const Surface = opaque {};
const Cairo = opaque {};
const Rectangle = extern struct { x: c_int, y: c_int, width: c_int, height: c_int };
const Matrix = extern struct { xx: f64, yx: f64, xy: f64, yy: f64, x0: f64, y0: f64 };

const pango_scale = 1024;
const cairo_format_a8 = 2;

// On Linux dlsym also searches the library's dependencies: Pango, Cairo and
// GObject.
const Api = struct {
    g_object_unref: *const fn (*anyopaque) callconv(.c) void,
    pango_cairo_font_map_new: *const fn () callconv(.c) ?*FontMap,
    pango_cairo_font_map_get_default: *const fn () callconv(.c) ?*FontMap,
    pango_font_map_create_context: *const fn (*FontMap) callconv(.c) *Context,
    pango_language_from_string: *const fn ([*:0]const u8) callconv(.c) *Language,
    pango_context_set_language: *const fn (*Context, *Language) callconv(.c) void,
    pango_context_set_base_gravity: *const fn (*Context, c_int) callconv(.c) void,
    pango_context_load_font: *const fn (*Context, *Description) callconv(.c) ?*anyopaque,
    pango_layout_new: *const fn (*Context) callconv(.c) *Layout,
    pango_font_description_new: *const fn () callconv(.c) *Description,
    pango_font_description_free: *const fn (*Description) callconv(.c) void,
    pango_font_description_set_family: *const fn (*Description, [*:0]const u8) callconv(.c) void,
    pango_font_description_set_absolute_size: *const fn (*Description, f64) callconv(.c) void,
    pango_font_description_set_weight: *const fn (*Description, c_int) callconv(.c) void,
    pango_font_description_set_style: *const fn (*Description, c_int) callconv(.c) void,
    pango_layout_set_font_description: *const fn (*Layout, *Description) callconv(.c) void,
    pango_attr_list_new: *const fn () callconv(.c) *Attributes,
    pango_attr_list_unref: *const fn (*Attributes) callconv(.c) void,
    pango_attr_list_insert: *const fn (*Attributes, *Attribute) callconv(.c) void,
    pango_attr_underline_new: *const fn (c_int) callconv(.c) *Attribute,
    pango_context_get_metrics: *const fn (*Context, *Description, ?*Language) callconv(.c) *Metrics,
    pango_font_metrics_get_strikethrough_position: *const fn (*Metrics) callconv(.c) c_int,
    pango_font_metrics_get_strikethrough_thickness: *const fn (*Metrics) callconv(.c) c_int,
    pango_font_metrics_unref: *const fn (*Metrics) callconv(.c) void,
    pango_layout_get_baseline: *const fn (*Layout) callconv(.c) c_int,
    pango_layout_set_attributes: *const fn (*Layout, *Attributes) callconv(.c) void,
    pango_layout_set_single_paragraph_mode: *const fn (*Layout, c_int) callconv(.c) void,
    pango_layout_set_width: *const fn (*Layout, c_int) callconv(.c) void,
    pango_layout_set_wrap: *const fn (*Layout, c_int) callconv(.c) void,
    pango_layout_set_text: *const fn (*Layout, [*]const u8, c_int) callconv(.c) void,
    pango_layout_get_line_count: *const fn (*Layout) callconv(.c) c_int,
    pango_layout_get_pixel_extents: *const fn (*Layout, ?*Rectangle, *Rectangle) callconv(.c) void,
    pango_cairo_show_layout: *const fn (*Cairo, *Layout) callconv(.c) void,

    cairo_format_stride_for_width: *const fn (c_int, c_int) callconv(.c) c_int,
    cairo_image_surface_create_for_data: *const fn ([*]u8, c_int, c_int, c_int, c_int) callconv(.c) *Surface,
    cairo_surface_destroy: *const fn (*Surface) callconv(.c) void,
    cairo_surface_flush: *const fn (*Surface) callconv(.c) void,
    cairo_surface_status: *const fn (*Surface) callconv(.c) c_int,
    cairo_create: *const fn (*Surface) callconv(.c) *Cairo,
    cairo_destroy: *const fn (*Cairo) callconv(.c) void,
    cairo_set_matrix: *const fn (*Cairo, *const Matrix) callconv(.c) void,
    cairo_move_to: *const fn (*Cairo, f64, f64) callconv(.c) void,
    cairo_rectangle: *const fn (*Cairo, f64, f64, f64, f64) callconv(.c) void,
    cairo_fill: *const fn (*Cairo) callconv(.c) void,
    cairo_status: *const fn (*Cairo) callconv(.c) c_int,

    fn load(lib: *std.DynLib) !Api {
        var api: Api = undefined;
        inline for (comptime std.meta.fieldNames(Api)) |name| {
            @field(api, name) = lib.lookup(@FieldType(Api, name), name) orelse return error.MissingLibrarySymbol;
        }
        return api;
    }
};

// PangoFc can queue shutdown on a detached fontconfig worker when the last
// map is released. Pin the library for the process, including after a failed
// Face.init. Layouts and contexts stay private to each face.
const Runtime = struct {
    // On glibc and musl pthread_once_t is an int and PTHREAD_ONCE_INIT is 0.
    extern "c" fn pthread_once(*c_int, *const fn () callconv(.c) void) c_int;
    var once: c_int = 0;
    var lib: std.DynLib = undefined;
    var loaded: (std.DynLib.Error || error{MissingLibrarySymbol})!Api = undefined;

    fn initialize() callconv(.c) void {
        lib = std.DynLib.open("libpangocairo-1.0.so.0") catch |err| {
            loaded = err;
            return;
        };
        loaded = Api.load(&lib);
    }

    fn get() !*const Api {
        if (pthread_once(&once, initialize) != 0) return error.FontUnavailable;
        if (loaded) |*api| return api else |err| return err;
    }
};

// Ask Pango's Fontconfig backend for installed families, not virtual Pango
// aliases or a Ghost's private fonts. This works without an X or Wayland display.
pub fn families(catalog: *@import("font_info.zig")) !void {
    _ = Runtime.get() catch return;
    const Config = opaque {};
    const Pattern = opaque {};
    const FontSet = extern struct { count: c_int, capacity: c_int, fonts: [*]*Pattern };
    const lib = &Runtime.lib;
    const reference = lib.lookup(*const fn (?*Config) callconv(.c) ?*Config, "FcConfigReference") orelse return;
    const destroy = lib.lookup(*const fn (*Config) callconv(.c) void, "FcConfigDestroy") orelse return;
    const fonts = lib.lookup(*const fn (*Config, c_int) callconv(.c) ?*const FontSet, "FcConfigGetFonts") orelse return;
    const string = lib.lookup(*const fn (*Pattern, [*:0]const u8, c_int, *[*:0]const u8) callconv(.c) c_int, "FcPatternGetString") orelse return;
    const config = reference(null) orelse return;
    defer destroy(config);
    const set = fonts(config, 0) orelse return; // FcSetSystem
    for (set.fonts[0..@intCast(set.count)]) |pattern| {
        var name: [*:0]const u8 = undefined;
        var index: c_int = 0;
        while (string(pattern, "family", index, &name) == 0) : (index += 1)
            try catalog.add(std.mem.span(name));
    }
}

fn pixelsFromPango(units: c_int) f64 {
    return @as(f64, @floatFromInt(units)) / pango_scale;
}

const Strike = struct { position: f64, thickness: f64 };

// Avoid modifying the process-wide Fontconfig setup. The private map owns
// a reference to its config; the frame keeps all backing memfds open.
fn addFiles(map: *FontMap, files: *const @import("font_files.zig")) void {
    const Config = opaque {};
    const lib = &Runtime.lib;
    const create = lib.lookup(*const fn () callconv(.c) ?*Config, "FcInitLoadConfigAndFonts") orelse return;
    const destroy = lib.lookup(*const fn (*Config) callconv(.c) void, "FcConfigDestroy") orelse return;
    const add = lib.lookup(*const fn (*Config, [*:0]const u8) callconv(.c) c_int, "FcConfigAppFontAddFile") orelse return;
    const attach = lib.lookup(*const fn (*FontMap, *Config) callconv(.c) void, "pango_fc_font_map_set_config") orelse return;
    const config = create() orelse return;
    defer destroy(config);
    for (files.entries[0..files.len]) |entry| {
        var buf: [48]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "/proc/self/fd/{d}\x00", .{entry.native.fd}) catch unreachable;
        _ = add(config, path[0 .. path.len - 1 :0]);
    }
    attach(map, config);
}

const gothic = "Noto Sans CJK JP,Noto Sans JP,Source Han Sans JP,IPAGothic,VL Gothic,sans-serif";
const LookupFamily = *const fn (*FontMap, [*:0]const u8) callconv(.c) ?*anyopaque;

// Appending the Balloon name to the selected face also changes Pango's
// per-glyph fallback (notably for mixed Latin and CJK). Choose one installed
// script family first, falling back to the original Balloon list as a unit.
// A null selection requests the system vertical Gothic fallback directly.
fn familyName(arena: Allocator, map: *FontMap, spec: m.Font) !?[:0]u8 {
    if (!spec.vertical and spec.fallback == null) return try arena.dupeSentinel(u8, spec.name, 0);
    const lookup = Runtime.lib.lookup(LookupFamily, "pango_font_map_get_family") orelse
        return try arena.printSentinel("{s},{s}", .{ spec.name, spec.fallback orelse gothic }, 0);
    const lists = [_]?Bytes{ spec.name, if (spec.vertical) spec.fallback else null };
    for (lists) |list| {
        var candidates = std.mem.tokenizeScalar(u8, list orelse break, ',');
        while (candidates.next()) |raw| {
            // The @ prefix names a Windows vertical variant. Linux uses
            // the original family with vertical OpenType substitutions.
            var name = std.mem.trim(u8, raw, " \t");
            if (spec.vertical and std.mem.startsWith(u8, name, "@")) name = name[1..];
            if (name.len == 0) continue;
            const family = try arena.dupeSentinel(u8, name, 0);
            if (std.ascii.eqlIgnoreCase(name, "serif") or std.ascii.eqlIgnoreCase(name, "sans-serif") or
                std.ascii.eqlIgnoreCase(name, "monospace") or lookup(map, family) != null)
                return family;
            arena.free(family);
        }
    }
    if (spec.vertical) return null;
    return try arena.dupeSentinel(u8, spec.fallback.?, 0);
}

// Ask about the selected face, not the fallback Pango would find for a
// Japanese sample. Latin-only and packaged fonts must switch *as a whole*.
// Pango exposes its borrowed HarfBuzz font since 1.44; older versions can
// still render with the system Gothic list without loading another library.
fn hasVerticalVariant(api: *const Api, context: *Context, desc: *Description) bool {
    const HbFont = opaque {};
    const HbFace = opaque {};
    const lib = &Runtime.lib;
    const hbFont = lib.lookup(*const fn (*anyopaque) callconv(.c) ?*HbFont, "pango_font_get_hb_font") orelse return false;
    const hbFace = lib.lookup(*const fn (*HbFont) callconv(.c) *HbFace, "hb_font_get_face") orelse return false;
    const features = lib.lookup(*const fn (*HbFace, u32, c_uint, *c_uint, [*]u32) callconv(.c) c_uint, "hb_ot_layout_table_get_feature_tags") orelse return false;
    const font = api.pango_context_load_font(context, desc) orelse return false;
    defer api.g_object_unref(font);
    const face = hbFace(hbFont(font) orelse return false);
    var offset: c_uint = 0;
    var tags: [32]u32 = undefined;
    while (true) {
        var count: c_uint = tags.len;
        const total = features(face, std.mem.readInt(u32, "GSUB", .big), offset, &count, &tags);
        for (tags[0..count]) |tag| {
            if (tag == std.mem.readInt(u32, "vert", .big) or tag == std.mem.readInt(u32, "vrt2", .big)) return true;
        }
        offset += count;
        if (count == 0 or offset >= total) return false;
    }
}

pub const Face = struct {
    api: *const Api,
    layout: *Layout,
    line_height: u32,
    vertical: bool,
    strike: ?Strike,

    pub fn init(arena: Allocator, spec: m.Font) !Face {
        const api = try Runtime.get();

        // Borrow Pango's per-thread system map across frames. Package fonts
        // must never change that map or retain the frame's private files.
        const map = if (spec.files != null)
            api.pango_cairo_font_map_new() orelse return error.FontUnavailable
        else
            api.pango_cairo_font_map_get_default() orelse return error.FontUnavailable;
        defer if (spec.files != null) api.g_object_unref(map);
        if (spec.files) |files| addFiles(map, files);
        const context = api.pango_font_map_create_context(map);
        defer api.g_object_unref(context);
        if (spec.vertical) {
            // Natural gravity keeps wide glyphs upright and uses vertical
            // punctuation, while narrow Latin follows the rotated baseline.
            api.pango_context_set_language(context, api.pango_language_from_string("ja"));
            api.pango_context_set_base_gravity(context, 1); // PANGO_GRAVITY_EAST
        }
        const layout = api.pango_layout_new(context);
        errdefer api.g_object_unref(layout);

        const desc = api.pango_font_description_new();
        defer api.pango_font_description_free(desc);
        const family = try familyName(arena, map, spec);
        if (family) |name| {
            defer arena.free(name);
            api.pango_font_description_set_family(desc, name);
        }
        api.pango_font_description_set_absolute_size(desc, @as(f64, @floatFromInt(spec.height)) * pango_scale);
        if (spec.bold) api.pango_font_description_set_weight(desc, 700); // PANGO_WEIGHT_BOLD
        if (spec.italic) api.pango_font_description_set_style(desc, 2); // PANGO_STYLE_ITALIC
        if (spec.vertical and (family == null or !hasVerticalVariant(api, context, desc))) {
            if (spec.files != null) {
                // Discard the private config as well: a package may use the
                // same family name as one of the system fallback fonts.
                if (Runtime.lib.lookup(*const fn (*FontMap, ?*anyopaque) callconv(.c) void, "pango_fc_font_map_set_config")) |attach|
                    attach(map, null);
            }
            api.pango_font_description_set_family(desc, gothic);
        }
        api.pango_layout_set_font_description(layout, desc);
        if (spec.underline and !spec.vertical) {
            const attrs = api.pango_attr_list_new();
            defer api.pango_attr_list_unref(attrs);
            api.pango_attr_list_insert(attrs, api.pango_attr_underline_new(1)); // PANGO_UNDERLINE_SINGLE
            api.pango_layout_set_attributes(layout, attrs);
        }

        // Pango 1.57 draws strikes across glyph ink, which has zero width
        // for spaces. Use the face metrics and draw over the whole advance.
        var strike: ?Strike = null;
        if (spec.strike) {
            const metrics = api.pango_context_get_metrics(context, desc, null);
            defer api.pango_font_metrics_unref(metrics);
            strike = .{
                .position = pixelsFromPango(api.pango_font_metrics_get_strikethrough_position(metrics)),
                .thickness = pixelsFromPango(api.pango_font_metrics_get_strikethrough_thickness(metrics)),
            };
        }

        // The caller controls line breaks. Cap native line width before
        // accumulating enough signed Pango units to overflow on long spans.
        api.pango_layout_set_single_paragraph_mode(layout, 1);
        api.pango_layout_set_width(layout, (1 << 20) * pango_scale);
        api.pango_layout_set_wrap(layout, 1); // PANGO_WRAP_CHAR
        var logical: Rectangle = undefined;
        api.pango_layout_get_pixel_extents(layout, null, &logical);
        if (logical.height <= 0) return error.FontUnavailable;
        return .{
            .api = api,
            .layout = layout,
            .line_height = if (spec.vertical) spec.height else @intCast(logical.height),
            .vertical = spec.vertical,
            .strike = strike,
        };
    }

    pub fn deinit(self: *Face) void {
        self.api.g_object_unref(self.layout);
    }

    fn shape(self: *Face, utf8: Bytes, ink: ?*Rectangle) !Rectangle {
        // Pango truncates at embedded NUL even with an explicit byte count.
        if (std.mem.findScalar(u8, utf8, 0) != null) return error.InvalidText;
        self.api.pango_layout_set_text(self.layout, utf8.ptr, @intCast(utf8.len));
        if (self.api.pango_layout_get_line_count(self.layout) > 1) return error.MaskTooLarge;
        var logical: Rectangle = undefined;
        self.api.pango_layout_get_pixel_extents(self.layout, ink, &logical);
        return logical;
    }

    pub fn measure(self: *Face, utf8: Bytes) !u32 {
        // Flow submits one cluster per vertical cell, including sideways
        // Latin. Its shaped advance affects centering, not the column width.
        if (self.vertical) {
            if (std.mem.findScalar(u8, utf8, 0) != null) return error.InvalidText;
            return if (utf8.len == 0) 0 else self.line_height;
        }
        const logical = try self.shape(utf8, null);
        return @intCast(logical.width);
    }

    pub fn paint(self: *Face, arena: Allocator, utf8: Bytes) !m.Mask {
        var ink: Rectangle = undefined;
        var logical = try self.shape(utf8, &ink);
        if (self.vertical and utf8.len != 0) {
            // Work in the unrotated layout coordinates until rasterization.
            // Center the logical box, not the ink: a vertical stop belongs
            // in the upper right of the cell, not at its center.
            const cell: c_int = @intCast(self.line_height);
            logical.x += @divFloor(logical.width - cell, 2);
            logical.y += @divFloor(logical.height - cell, 2);
            logical.width = cell;
            logical.height = cell;
        }
        const api = self.api;
        var strike_y: f64 = undefined;
        if (self.strike) |strike| {
            // The baseline can move with fallback fonts. Include the strike
            // even if the glyphs lie entirely below it (e.g. a period).
            strike_y = if (self.vertical)
                @as(f64, @floatFromInt(logical.y)) + (@as(f64, @floatFromInt(logical.height)) - strike.thickness) / 2
            else
                pixelsFromPango(api.pango_layout_get_baseline(self.layout)) - strike.position;
            const top: c_int = @intFromFloat(@floor(strike_y));
            const bottom: c_int = @intFromFloat(@ceil(strike_y + strike.thickness));
            if (ink.width == 0 or ink.height == 0) {
                ink = .{ .x = logical.x, .y = top, .width = logical.width, .height = bottom - top };
            } else if (logical.width > 0) {
                const right = @max(ink.x + ink.width, logical.x + logical.width);
                const end = @max(ink.y + ink.height, bottom);
                ink.x = @min(ink.x, logical.x);
                ink.y = @min(ink.y, top);
                ink.width = right - ink.x;
                ink.height = end - ink.y;
            }
        }
        if (ink.width == 0 or ink.height == 0) return .{ .pixels = &.{}, .width = 0, .height = 0, .stride = 0 };
        // Cairo image surfaces are limited to signed 16-bit dimensions.
        if (ink.width > 32767 or ink.height > 32767) return error.MaskTooLarge;
        const width = if (self.vertical) ink.height else ink.width;
        const height = if (self.vertical) ink.width else ink.height;
        const stride = api.cairo_format_stride_for_width(cairo_format_a8, width);
        if (stride <= 0 or stride * height > 64 * 1024 * 1024) return error.MaskTooLarge;
        const pixels = try arena.alignedAlloc(u8, .@"16", @intCast(stride * height));
        errdefer arena.free(pixels);
        @memset(pixels, 0);
        const surface = api.cairo_image_surface_create_for_data(pixels.ptr, cairo_format_a8, width, height, stride);
        defer api.cairo_surface_destroy(surface);
        const cr = api.cairo_create(surface);
        defer api.cairo_destroy(cr);
        // Rotate clockwise directly into the final A8 surface. East-gravity
        // glyphs have already been counter-rotated by Pango.
        if (self.vertical) api.cairo_set_matrix(cr, &.{
            .xx = 0,
            .yx = 1,
            .xy = -1,
            .yy = 0,
            .x0 = @floatFromInt(width),
            .y0 = 0,
        });
        // The default source is opaque. Targeting A8 records only coverage,
        // including bearings and overhang outside the logical advance.
        api.cairo_move_to(cr, @floatFromInt(-ink.x), @floatFromInt(-ink.y));
        api.pango_cairo_show_layout(cr, self.layout);
        if (self.strike) |strike| {
            api.cairo_rectangle(cr, @floatFromInt(logical.x - ink.x), strike_y - @as(f64, @floatFromInt(ink.y)), @floatFromInt(logical.width), strike.thickness);
            api.cairo_fill(cr);
        }
        api.cairo_surface_flush(surface);
        if (api.cairo_status(cr) != 0 or api.cairo_surface_status(surface) != 0) return error.FontRenderFailed;
        return .{
            .pixels = pixels,
            .width = @intCast(width),
            .height = @intCast(height),
            .stride = @intCast(stride),
            .x = if (self.vertical) logical.y + logical.height - ink.y - ink.height else ink.x - logical.x,
            .y = if (self.vertical) ink.x - logical.x else ink.y - logical.y,
        };
    }
};

fn testFace(spec: m.Font) !Face {
    const builtin = @import("builtin");
    if (builtin.os.tag != .linux or !builtin.link_libc) return error.SkipZigTest;
    return Face.init(std.testing.allocator, spec) catch |err| switch (err) {
        error.FileNotFound => error.SkipZigTest,
        else => err,
    };
}

fn hasInk(mask: m.Mask) bool {
    for (0..mask.height) |y| {
        for (mask.pixels[y * mask.stride ..][0..mask.width]) |alpha| {
            if (alpha != 0) return true;
        }
    }
    return false;
}

test "script typography repeated missing font on choices leaves room for a later bundled face" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    // Use a real host font as a temporary package asset; don't ship a font or
    // assume a distro-specific file path.
    _ = try Runtime.get();
    const Pattern = opaque {};
    const lib = &Runtime.lib;
    const parse = lib.lookup(*const fn ([*:0]const u8) callconv(.c) ?*Pattern, "FcNameParse") orelse return error.SkipZigTest;
    const match = lib.lookup(*const fn (?*anyopaque, *Pattern, *c_int) callconv(.c) ?*Pattern, "FcFontMatch") orelse return error.SkipZigTest;
    const get = lib.lookup(*const fn (*Pattern, [*:0]const u8, c_int, *[*:0]const u8) callconv(.c) c_int, "FcPatternGetString") orelse return error.SkipZigTest;
    const release = lib.lookup(*const fn (*Pattern) callconv(.c) void, "FcPatternDestroy") orelse return error.SkipZigTest;
    const query = parse("DejaVu Sans Mono") orelse return error.SkipZigTest;
    defer release(query);
    var result: c_int = undefined;
    const font = match(null, query, &result) orelse return error.SkipZigTest;
    defer release(font);
    var file: [*:0]const u8 = undefined;
    var family: [*:0]const u8 = undefined;
    if (get(font, "file", 0, &file) != 0 or get(font, "family", 0, &family) != 0 or
        !std.mem.eql(u8, std.mem.span(family), "DejaVu Sans Mono")) return error.SkipZigTest;
    const data = try std.Io.Dir.cwd().readFileAlloc(io, std.mem.span(file), a, .limited(8 << 20));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "included.ttf", .data = data });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var player = @import("../player.zig").Player.init(std.testing.allocator, 0, null);
    defer player.deinit();
    const choices = comptime blk: {
        var text: Bytes = "";
        for (0..32) |_| text = text ++ "\\q[i,x]";
        break :blk text;
    };
    try player.start("\\_q\\f[name,missing.ttf]" ++ choices ++ "\\n\\f[name,included.ttf]\\q[iMi,mono]", false, 0);
    try std.testing.expect((try player.step(0)).? == .finished);
    const actor = (try player.actors(a))[0];
    var files: @import("font_files.zig") = .{};
    defer files.deinit();
    try files.load(io, a, root, "", actor.spans);
    try std.testing.expectEqualStrings("DejaVu Sans Mono", try files.families(a, "included.ttf"));
    const labels = try a.alloc(m.Label, actor.links.len);
    for (labels, actor.links) |*label, link| label.* = .{ .text = link.label };
    const page = (try @import("../balloon.zig").plain(a, 0, .{
        .text = actor.text,
        .spans = actor.spans,
        .labels = labels,
        .font_files = &files,
    })).page;
    var expected = try testFace(.{ .name = "DejaVu Sans Mono", .height = 16 });
    defer expected.deinit();
    const last = page.runs[page.runs.len - 1];
    try std.testing.expectEqual(32, last.label);
    try std.testing.expectEqual(try expected.measure("iMi"), @as(u32, @intCast(last.bounds.width())));
}

test "Pango shapes UTF-8 and keeps independent masks alive after releasing a face" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const spec: m.Font = .{ .name = "YASSP Missing Family,sans-serif", .height = 24 };
    const first = blk: {
        var face = try testFace(spec);
        defer face.deinit();
        try std.testing.expectEqual(try face.measure("é"), try face.measure("e\u{301}"));
        const ja = try face.paint(a, "こんにちは");
        try std.testing.expect(hasInk(ja));
        try std.testing.expect(ja.width > try face.measure("こ"));
        const latin = try face.paint(a, "Ag");
        try std.testing.expect(hasInk(latin));
        try std.testing.expect(!std.mem.eql(u8, ja.pixels, latin.pixels));
        break :blk ja;
    };
    var next = try testFace(spec);
    defer next.deinit();
    const again = try next.paint(a, "こんにちは");
    try std.testing.expectEqualSlices(u8, again.pixels, first.pixels);
}

test "Pango resolves Japanese through installed fallback fonts for a Latin family" {
    var face = try testFace(.{ .name = "DejaVu Sans", .height = 24 });
    defer face.deinit();
    // Minimal Linux installations need not have any kana fonts. Don't claim
    // fallback coverage for a missing-glyph box.
    const unknown = Runtime.lib.lookup(*const fn (*Layout) callconv(.c) c_int, "pango_layout_get_unknown_glyphs_count") orelse return error.MissingLibrarySymbol;
    _ = try face.measure("ば");
    if (unknown(face.layout) != 0) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const composed = try face.paint(arena.allocator(), "ば");
    const decomposed = try face.paint(arena.allocator(), "は\u{3099}");
    try std.testing.expect(hasInk(composed));
    try std.testing.expectEqualSlices(u8, composed.pixels, decomposed.pixels);
}

test "Pango vertical centers sideways Latin in one cell and leaves the underline to the renderer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face = try testFace(.{ .height = 40, .vertical = true, .underline = true });
    defer face.deinit();
    try std.testing.expectEqual(40, face.line_height);
    try std.testing.expectEqual(40, try face.measure("i"));
    try std.testing.expectEqual(40, try face.measure("e\u{301}"));
    try std.testing.expectEqual(0, try face.measure(""));
    try std.testing.expectError(error.InvalidText, face.measure("i\x00"));
    try std.testing.expect(!hasInk(try face.paint(arena.allocator(), " ")));
    const latin = try face.paint(arena.allocator(), "i");
    try std.testing.expect(hasInk(latin) and latin.width > latin.height);
    const center_y = latin.y + @as(i32, @intCast(latin.height / 2));
    try std.testing.expect(@abs(center_y - 20) <= 5);
}

fn requireFamilies(api: *const Api, names: []const [:0]const u8) !void {
    const family = Runtime.lib.lookup(LookupFamily, "pango_font_map_get_family") orelse return error.SkipZigTest;
    const map = api.pango_cairo_font_map_new() orelse return error.FontUnavailable;
    defer api.g_object_unref(map);
    for (names) |name| if (family(map, name) == null) return error.SkipZigTest;
}

test "Pango vertical shapes Japanese punctuation and keeps fullwidth text upright" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var face = try testFace(.{ .name = "Noto Sans CJK JP", .height = 48, .vertical = true });
    defer face.deinit();
    // Skip systems without the Japanese font used for the ink comparisons.
    try requireFamilies(face.api, &.{"Noto Sans CJK JP"});

    const one = try face.paint(a, "一");
    const prolonged = try face.paint(a, "ー");
    const stop = try face.paint(a, "。");
    const wide = try face.paint(a, "Ｉ");
    try std.testing.expect(hasInk(one) and one.width > one.height);
    try std.testing.expect(hasInk(prolonged) and prolonged.height > prolonged.width);
    try std.testing.expect(hasInk(stop) and stop.x > 24 and stop.y < 24);
    try std.testing.expect(hasInk(wide) and wide.height > wide.width);
    try std.testing.expectEqual(48, try face.measure("は\u{3099}"));
    try std.testing.expectEqualSlices(u8, (try face.paint(a, "ば")).pixels, (try face.paint(a, "は\u{3099}")).pixels);
}

test "Pango vertical replaces a Latin-only face with Japanese Gothic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var missing = try testFace(.{ .name = "YASSP Missing Family", .height = 40, .vertical = true });
    defer missing.deinit();
    var latin = try testFace(.{ .name = "DejaVu Sans Mono", .height = 40, .vertical = true });
    defer latin.deinit();
    // A test using only kana would also pass with per-glyph fallback, leaving
    // the Latin portion of the vertical column in the wrong family.
    const fallback = try missing.paint(a, "W");
    try std.testing.expect(hasInk(fallback));
    try std.testing.expectEqualSlices(u8, fallback.pixels, (try latin.paint(a, "W")).pixels);
}

test "Pango vertical preserves the first installed vertical serif in an explicit family list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var missing = try testFace(.{ .name = "YASSP Missing Family", .height = 40, .vertical = true });
    defer missing.deinit();
    try requireFamilies(missing.api, &.{ "Noto Serif CJK JP", "Noto Sans CJK JP" });
    var serif = try testFace(.{ .name = "YASSP Missing Family, @Noto Serif CJK JP", .height = 40, .vertical = true });
    defer serif.deinit();
    const mincho = try serif.paint(a, "永");
    try std.testing.expect(hasInk(mincho));
    try std.testing.expect(!std.mem.eql(u8, mincho.pixels, (try missing.paint(a, "永")).pixels));
}

test "Pango vertical strike covers the height of a blank cell" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face = try testFace(.{ .height = 40, .vertical = true, .strike = true });
    defer face.deinit();
    const strike = try face.paint(arena.allocator(), " ");
    try std.testing.expect(hasInk(strike) and strike.width < strike.height);
    try std.testing.expectEqual(0, strike.y);
    try std.testing.expectEqual(40, strike.height);
    try std.testing.expect(@abs(strike.x - 20) <= 3);
}

test "Pango RTL ink is relative to the logical origin, not the layout limit" {
    var face = try testFace(.{ .height = 24 });
    defer face.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const width = try face.measure("שלום");
    const rtl = try face.paint(arena.allocator(), "שלום");
    try std.testing.expect(width > 0 and width < 512);
    try std.testing.expect(hasInk(rtl));
    try std.testing.expect(@abs(rtl.x) < width);
}

test "Pango draws literal markup and rejects embedded NUL rather than dropping the suffix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face = try testFace(.{});
    defer face.deinit();
    const tagged = "<b>X</b>";
    const x = try face.measure("X");
    try std.testing.expect(try face.measure(tagged) > x * 2);
    const mask = try face.paint(arena.allocator(), tagged);
    try std.testing.expect(mask.width > x * 2 and hasInk(mask));
    try std.testing.expectError(error.InvalidText, face.measure("X\x00Y"));
    try std.testing.expectError(error.InvalidText, face.paint(arena.allocator(), "X\x00Y"));
}

test "Pango uses pixel size and applies underline and strike to otherwise blank text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var plain = try testFace(.{ .name = "sans-serif", .height = 16 });
    defer plain.deinit();
    var large = try testFace(.{ .name = "sans-serif", .height = 36, .bold = true, .italic = true });
    defer large.deinit();
    try std.testing.expect(large.line_height > plain.line_height);
    try std.testing.expect(try large.measure("Balloon") > try plain.measure("Balloon"));
    try std.testing.expect((try large.paint(a, "Ag")).height > (try plain.paint(a, "Ag")).height);
    try std.testing.expectEqual(0, try plain.measure(""));
    try std.testing.expect(!hasInk(try plain.paint(a, "")));
    try std.testing.expect(try plain.measure("   ") > 0);
    try std.testing.expect(!hasInk(try plain.paint(a, "   ")));
    var underline = try testFace(.{ .height = 24, .underline = true });
    defer underline.deinit();
    var strike = try testFace(.{ .height = 24, .strike = true });
    defer strike.deinit();
    const lower = try underline.paint(a, "   ");
    const middle = try strike.paint(a, "   ");
    try std.testing.expect(hasInk(lower) and hasInk(middle));
    try std.testing.expect(lower.y > middle.y);
}

test "Pango strike spans the advance even when punctuation ink lies below the line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face = try testFace(.{ .height = 24, .strike = true });
    defer face.deinit();
    const text = "   .   ";
    const advance = try face.measure(text);
    const mask = try face.paint(arena.allocator(), text);
    try std.testing.expect(mask.x <= 0 and mask.x + @as(i32, @intCast(mask.width)) >= advance);
    const start: usize = @intCast(-mask.x);
    for (0..mask.height) |y| {
        const row = mask.pixels[y * mask.stride + start ..][0..advance];
        if (std.mem.findScalar(u8, row, 0) == null) return;
    }
    return error.TestExpectedStrike;
}

test "Pango weight and slant affect the glyphs independently of size" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var spec: m.Font = .{ .name = "DejaVu Sans", .height = 24 };
    var plain = try testFace(spec);
    defer plain.deinit();
    const normal = try plain.paint(a, "Balloon");
    spec.bold = true;
    var bold = try testFace(spec);
    defer bold.deinit();
    const heavier = try bold.paint(a, "Balloon");
    spec.bold = false;
    spec.italic = true;
    var italic = try testFace(spec);
    defer italic.deinit();
    const slanted = try italic.paint(a, "Balloon");
    try std.testing.expect(!std.mem.eql(u8, normal.pixels, heavier.pixels));
    try std.testing.expect(!std.mem.eql(u8, normal.pixels, slanted.pixels));
}

test "Pango face setup failure and repeated teardown preserve independent styles" {
    {
        var first = try testFace(.{});
        defer first.deinit();
        try std.testing.expect(try first.measure("Hello") > 0);
    }
    try std.testing.expectError(error.OutOfMemory, Face.init(std.testing.failing_allocator, .{ .name = "sans-serif" }));
    for (0..8) |i| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const decorated = i % 2 == 0;
        var face = try Face.init(arena.allocator(), .{ .height = 22, .underline = decorated, .italic = !decorated });
        defer face.deinit();
        const mask = try face.paint(arena.allocator(), "   ");
        try std.testing.expectEqual(decorated, hasInk(mask));
    }
}

test "Pango rejects oversized ink before allocating a mask" {
    var face = try testFace(.{ .height = 128 });
    defer face.deinit();
    const wide: [1024]u8 = @splat('W');
    try std.testing.expectError(error.MaskTooLarge, face.paint(std.testing.allocator, &wide));
}
