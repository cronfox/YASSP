//! A snapshot of an unpacked Balloon. All strings are literal, not commands.
const std = @import("std");
const surface = @import("surface.zig");
const sm = @import("surface/model.zig");
const Face = @import("balloon/font.zig").Face;
const positioning = @import("balloon/positioning.zig");
const paint = @import("balloon/paint.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;

pub const model = @import("balloon/model.zig");
pub const descriptor = @import("balloon/descriptor.zig");
pub const geometry = @import("balloon/geometry.zig");
pub const styles = @import("balloon/styles.zig");
pub const names = @import("balloon/names.zig");
pub const flow = @import("balloon/flow.zig");
pub const Options = model.Options;
pub const max_text = 64 * 1024;

pub const Result = struct {
    canvas: sm.Canvas,
    asset: Bytes,
    scope: u32,
    id: u32,
    input: bool,
    geometry: model.Geometry,
    page: model.Page,
};

fn checkText(text: Bytes, remaining: *usize) !void {
    if (text.len > remaining.*) return error.TextTooLong;
    remaining.* -= text.len;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    if (std.mem.findScalar(u8, text, 0) != null) return error.InvalidText;
}

fn validate(id: u32, opt: Options) !void {
    if (opt.input) {
        if (id > 5 or opt.labels.len != 0 or opt.marker or opt.disabled) return error.InvalidBalloonInput;
    } else if (opt.pressed != null or opt.placeholder) return error.InvalidBalloonInput;
    if (opt.selected) |index| if (index >= opt.labels.len) return error.InvalidSelection;
    if (opt.font_height) |height| if (height == 0 or height > 512) return error.InvalidFontHeight;
    var remaining: usize = max_text;
    try checkText(opt.text, &remaining);
    if (opt.labels.len > 4096) return error.TooManyLabels;
    for (opt.labels) |label| {
        if (label.text.len == 0) return error.EmptyLabel;
        try checkText(label.text, &remaining);
    }
    for ([_]?Bytes{ opt.sender, opt.number, opt.font }) |item| {
        const value = item orelse continue;
        if (std.mem.findAny(u8, value, "\r\n") != null) return error.InvalidText;
        try checkText(value, &remaining);
    }
}

const Parts = struct {
    loader: *surface.Loader,
    fields: *const model.Fields,
    scope: u32,
    outside: bool,

    fn get(self: Parts, kind: model.Part, frame: u32, required: bool) !?sm.Bitmap {
        const list = try names.parts(self.loader.arena, self.fields, self.scope, kind, frame);
        if (try self.loader.firstImage(list)) |item| return item.bitmap;
        if (required) return error.BalloonPartNotFound;
        return null;
    }

    fn draw(self: Parts, dst: sm.Bitmap, kind: model.Part, frame: u32, pos: model.Point, required: bool) !void {
        const image = try self.get(kind, frame, required) orelse return;
        paint.image(dst, image, pos, self.outside);
    }

    fn buttons(self: Parts, dst: sm.Bitmap, box: *model.Rect, id: u32, opt: Options) !void {
        var right = box.right;
        var top = box.bottom;
        inline for (.{ "cancel", "ok", "mode" }) |button| {
            const pressed = opt.pressed != null and std.mem.eql(u8, @tagName(opt.pressed.?), button);
            const kind = if (pressed) @field(model.Part, button ++ "_down") else @field(model.Part, button ++ "_up");
            if (try self.get(kind, 0, pressed)) |image| {
                right -= @intCast(image.width);
                const y = box.bottom - @as(i32, @intCast(image.height));
                paint.image(dst, image, .{ .x = right, .y = y }, self.outside);
                right -= 2;
                top = @min(top, y - 2);
            }
        }
        if (id == 5) box.bottom = @max(box.top, top) else box.right = @max(box.left, right);
    }
};

fn decoration(theme: *const model.Styles, opt: Options, index: u32) model.Decoration {
    const selected = opt.selected == index;
    return switch (opt.labels[index].kind) {
        .choice => if (selected) theme.selected else theme.choice,
        .anchor => if (selected) theme.hovered else theme.anchor,
        .visited => if (selected) theme.hovered else theme.visited,
    };
}

// SSP advances body rows by the requested pixel height plus two, not by
// the font mapper's variable leading. The native metrics still size masks.
const BodyMetrics = struct {
    face: *Face,
    line_height: u32,

    pub fn measure(self: BodyMetrics, text: Bytes) !u32 {
        return self.face.measure(text);
    }
};

fn drawBody(arena: Allocator, dst: sm.Bitmap, geo: model.Geometry, opt: Options, theme: *const model.Styles, indent: u32) !model.Page {
    if (opt.text.len == 0 and opt.labels.len == 0) return .{};
    var spec = if (opt.input) theme.box else if (opt.disabled) theme.disabled else theme.body;
    if (opt.placeholder) spec.color = theme.placeholder;
    if (opt.font) |name| spec.name = name;
    if (opt.font_height) |height| spec.height = height;
    const vertical = geo.vertical and !opt.input;
    const underline = vertical and spec.underline;
    if (vertical) spec.underline = false;
    var face = try Face.init(arena, spec);
    defer face.deinit();
    const metrics: BodyMetrics = .{ .face = &face, .line_height = @as(u32, spec.height) + 2 };
    const dy = @divTrunc(@as(i32, spec.height) - @as(i32, @intCast(face.line_height)), 2);
    const page = try flow.layout(arena, geo, opt, metrics, indent);
    const clip = if (opt.input) geo.box else geo.valid;
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    for (page.runs) |run| {
        defer _ = scratch.reset(.retain_capacity);
        const pos = model.Point{ .x = run.bounds.left, .y = run.bounds.top + dy };
        const mask = try face.paint(scratch.allocator(), run.text);
        const style = if (run.label) |i| decoration(theme, opt, i) else null;
        const raster = if (style) |s| paint.usesRasterOp(s) else false;
        const font = if (!raster and style != null) style.?.font else spec;
        var cell = run.bounds;
        if (vertical) {
            // A narrow glyph is centered in a square cell. Underline the
            // column, not the individual glyph's horizontal baseline.
            const step: i32 = @intCast(metrics.line_height);
            cell.left -= @divFloor(step - cell.width(), 2);
            cell.right = cell.left + step;
        }
        if (style) |s| if (!raster) paint.decorate(dst, cell, clip, s, vertical);
        paint.text(dst, mask, pos, clip, font);
        if (underline) paint.decorate(dst, cell, clip, .{ .underline = true, .pen = font.color }, true);
        if (style) |s| if (raster) paint.decorate(dst, cell, clip, s, vertical);
    }
    return page;
}

// The counter grows back from its terminal edge; the sender grows forward
// but is clipped by sstpmessage.xr/yb. Neither is part of the body page.
fn caption(arena: Allocator, dst: sm.Bitmap, geo: model.Geometry, spec: model.Font, text: Bytes, counter: bool) !void {
    if (text.len == 0) return;
    var face = try Face.init(arena, spec);
    defer face.deinit();
    var pos = if (counter) geo.number else geo.sender;
    var clip: model.Rect = .{ .left = 0, .top = 0, .right = @intCast(dst.width), .bottom = @intCast(dst.height) };
    if (!geo.vertical) {
        if (!counter) clip.right = @min(clip.right, geo.sender_end);
        const room = if (counter) pos.x else clip.right - pos.x;
        if (room <= 0 or pos.y >= clip.bottom) return;
        const visible = try flow.fitSpan(&face, text, @intCast(room), counter);
        if (counter) pos.x -= @intCast(try face.measure(visible));
        paint.text(dst, try face.paint(arena, visible), pos, clip, spec);
        return;
    }
    const step: i32 = @intCast(face.line_height);
    if (counter) {
        const n: i32 = @intCast(try std.unicode.utf8CountCodepoints(text));
        pos.y = try std.math.sub(i32, pos.y, try std.math.mul(i32, step, n));
    } else clip.bottom = @min(clip.bottom, geo.sender_end);
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    while (it.nextCodepointSlice()) |glyph| : (pos.y += step) {
        if (pos.y >= clip.bottom) break;
        if (pos.y + step <= 0) continue;
        const advance: i32 = @intCast(try face.measure(glyph));
        const pen: model.Point = .{ .x = pos.x + @divFloor(step - advance, 2), .y = pos.y };
        paint.text(dst, try face.paint(scratch.allocator(), glyph), pen, clip, spec);
        _ = scratch.reset(.retain_capacity);
    }
}

/// Data and output pixels borrow the caller's arena. No window, Ghost or DLL
/// is opened. Blank and image-only Balloons do not initialize a font backend.
pub fn render(io: Io, arena: Allocator, dir: Bytes, id: u32, opt: Options) !Result {
    try validate(id, opt);
    var loader = try surface.Loader.open(io, arena, dir);
    defer loader.close();
    const base = try loader.textFile("descript.txt") orelse return error.MissingBalloonDescriptor;
    var fields = try descriptor.parse(arena, base, "");
    loader.alpha = surface.alphaMode(fields.get("use_self_alpha") orelse "0");
    loader.paint_black = descriptor.boolean(fields.get("paint_transparent_region_black"), loader.alpha == .key);
    const candidates = try names.backgrounds(arena, opt.scope, id, opt.input);
    const bg = try loader.firstImage(candidates) orelse return error.BalloonNotFound;
    const sidecar = try std.fmt.allocPrint(arena, "{s}s.txt", .{bg.name[0 .. bg.name.len - 4]});
    if (try loader.textFile(sidecar)) |local| fields.local = (try descriptor.parse(arena, "", local)).local;
    const dst = bg.bitmap;
    // This is now the mutable output, never a source in the overlay cache.
    loader.cache.clearRetainingCapacity();
    const fallback = opt.input and id == 5 and !std.mem.eql(u8, bg.name, "balloonc5.png");
    if (opt.input and !fallback and !descriptor.boolean(fields.get("use_input_alpha"), false)) {
        for (dst.pixels) |*p| if (p.a != 0) {
            p.a = 255;
        };
    }
    var geo = try geometry.resolve(&fields, dst.width, dst.height, if (opt.input and !fallback) id else null);
    const center = dst.at(dst.width / 2, dst.height / 2);
    var theme = try styles.resolve(&fields, .{ .r = center.r, .g = center.g, .b = center.b });
    const parts = Parts{
        .loader = &loader,
        .fields = &fields,
        .scope = opt.scope,
        .outside = descriptor.boolean(fields.get("overlay_outside_balloon"), false),
    };
    if (opt.input) {
        if (fallback) {
            geo.box = geo.valid;
            theme.box = theme.body;
        }
        if (id == 5) theme.box.height = theme.body.height;
        try parts.buttons(dst, &geo.box, id, opt);
        paint.fill(dst, geo.box, theme.box_background);
    }
    const marker = if (opt.marker) try parts.get(.marker, 0, true) else null;
    const indent = if (marker) |icon| (if (geo.vertical) icon.height else icon.width) + 2 else 0;
    const page = try drawBody(arena, dst, geo, opt, &theme, indent);
    if (marker) |icon| {
        var pos = geo.origin;
        if (geo.vertical) pos.x -= @intCast(icon.width);
        if (page.first == 0) paint.image(dst, icon, pos, parts.outside);
    }
    if (opt.up or page.first != 0) try parts.draw(dst, .arrow_up, 0, geo.arrow[0], opt.up);
    if (opt.down or page.first + page.visible < page.lines) try parts.draw(dst, .arrow_down, 0, geo.arrow[1], opt.down);
    if (opt.wait) try parts.draw(dst, .wait, 0, geo.wait, true);
    if (opt.online) |frame| try parts.draw(dst, .online, frame, geo.online, true);
    if (opt.sender) |sender| {
        try parts.draw(dst, .sstp, 0, geo.sstp, false);
        try caption(arena, dst, geo, theme.sender, sender, false);
    }
    if (opt.number) |number| try caption(arena, dst, geo, theme.number, number, true);
    return .{ .canvas = .{ .bitmap = dst }, .asset = bg.name, .scope = opt.scope, .id = id, .input = opt.input, .geometry = geo, .page = page };
}

/// Place a snapshot next to one Shell surface, preserving both extents.
pub fn beside(io: Io, arena: Allocator, output: Allocator, result: Result, dir: Bytes, id: u32) !sm.Canvas {
    var meta: surface.Metadata = .{};
    const character = try surface.renderWithOptions(io, arena, dir, id, .{ .scope = result.scope }, .{ .metadata = &meta });
    const balloon = result.canvas.bitmap;
    // Input numbers select box types, never the side of the character.
    const body_id = if (result.input) 0 else result.id;
    const point = try positioning.place(meta.descriptor, meta.surface, result.scope, body_id, character, balloon, result.geometry);
    const left = @min(0, point.x);
    const top = @min(0, point.y);
    const width = @max(@as(i32, @intCast(character.bitmap.width)), point.x + @as(i32, @intCast(balloon.width))) - left;
    const height = @max(@as(i32, @intCast(character.bitmap.height)), point.y + @as(i32, @intCast(balloon.height))) - top;
    const x = try std.math.add(i32, character.x, left);
    const y = try std.math.add(i32, character.y, top);
    const dst = try sm.Bitmap.init(output, @intCast(width), @intCast(height));
    @memset(dst.pixels, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    paint.image(dst, character.bitmap, .{ .x = -left, .y = -top }, true);
    paint.image(dst, balloon, .{ .x = point.x - left, .y = point.y - top }, true);
    return .{ .bitmap = dst, .x = x, .y = y };
}

test {
    _ = @import("balloon_test.zig");
    _ = @import("balloon/windows_font.zig");
    _ = @import("balloon/linux_font.zig");
}
