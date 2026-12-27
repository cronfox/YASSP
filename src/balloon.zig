//! A snapshot of an unpacked Balloon. All strings are literal, not commands.
const std = @import("std");
const surface = @import("surface.zig");
const sm = @import("surface/model.zig");
const t = @import("live_types.zig");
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

pub const slider = @import("balloon/slider.zig");
pub const Buttons = struct {
    ok: ?model.Rect = null,
    cancel: ?model.Rect = null,
    slider: ?slider.Track = null,
};

pub const Result = struct {
    canvas: sm.Canvas,
    asset: Bytes,
    scope: u32,
    id: u32,
    input: bool,
    geometry: model.Geometry,
    page: model.Page,
    buttons: Buttons = .{},
    editor_height: u32 = 0,
    alternate: ?Alternate = null,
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
    if (opt.spans.len == 0) {
        for (opt.labels) |label| {
            if (label.text.len == 0) return error.EmptyLabel;
            try checkText(label.text, &remaining);
        }
    } else {
        // Inline labels are already part of opt.text. Only the font family
        // is additional text passed to a native backend.
        for (opt.spans) |span| {
            const name = span.style.name orelse continue;
            if (std.mem.findAny(u8, name, "\r\n") != null) return error.InvalidText;
            var limit: usize = max_text;
            try checkText(name, &limit);
        }
    }
    for ([_]?Bytes{ opt.sender, opt.number, opt.font }) |item| {
        const value = item orelse continue;
        if (std.mem.findAny(u8, value, "\r\n") != null) return error.InvalidText;
        // Persistent captions are not part of the dialogue's byte budget.
        var limit: usize = max_text;
        try checkText(value, &limit);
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

    fn online(self: Parts, frame: u32, optional: bool) !?sm.Bitmap {
        return self.get(.online, frame, !optional) catch |err| {
            if (!optional) return err;
            // A damaged decoration must not take down the resident. Keep
            // resource limits, cancellation and allocation failures intact.
            return switch (err) {
                error.InvalidPng, error.InvalidImageSize, error.UnsupportedAnimatedPng, error.ImageBudgetExceeded, error.EndOfStream, error.UnexpectedEndOfFile, error.FileTooBig, error.AccessDenied, error.PermissionDenied, error.UnsafeShellPath, error.TooManyShellFiles, error.InputOutput => null,
                else => err,
            };
        };
    }

    fn draw(self: Parts, dst: sm.Bitmap, kind: model.Part, frame: u32, pos: model.Point, required: bool) !void {
        const image = try self.get(kind, frame, required) orelse return;
        paint.image(dst, image, pos, self.outside);
    }

    fn buttons(self: Parts, dst: sm.Bitmap, box: *model.Rect, id: u32, opt: Options) !Buttons {
        var hits: Buttons = .{};
        var right = box.right;
        var top = box.bottom;
        inline for (.{ "cancel", "ok", "mode" }) |button| {
            const pressed = opt.pressed != null and std.mem.eql(u8, @tagName(opt.pressed.?), button);
            const kind = if (pressed) @field(model.Part, button ++ "_down") else @field(model.Part, button ++ "_up");
            if (try self.get(kind, 0, pressed)) |image| {
                right -= @intCast(image.width);
                const y = box.bottom - @as(i32, @intCast(image.height));
                paint.image(dst, image, .{ .x = right, .y = y }, self.outside);
                if (comptime @hasField(Buttons, button)) {
                    @field(hits, button) = .{ .left = right, .right = right + @as(i32, @intCast(image.width)), .top = y, .bottom = box.bottom };
                }
                right -= 2;
                top = @min(top, y - 2);
            }
        }
        if (id == 5) box.bottom = @max(box.top, top) else box.right = @max(box.left, right);
        return hits;
    }
};

// Native maps and device contexts are expensive. Share faces across color
// and link changes, bounding the active resources even for long scripts.
const BodyFonts = struct {
    arena: Allocator,
    base: model.Font,
    theme: *const model.Styles,
    files: ?*const @import("balloon/font_files.zig"),
    vertical: bool,
    spans: []const t.Span,
    entries: [8]?Entry = @splat(null),
    next: usize = 0,

    const Entry = struct { font: model.Font, face: Face };

    fn deinit(self: *BodyFonts) void {
        for (&self.entries) |*slot| if (slot.*) |*entry| entry.face.deinit();
    }

    fn font(self: *const BodyFonts, index: ?u32) model.Font {
        var result = self.base;
        const span = &self.spans[index orelse return result];
        const style = &span.style;
        const disabled = &self.theme.disabled;
        if (style.local_fonts) result.files = self.files;
        inline for (.{ "name", "bold", "italic", "underline", "strike" }) |key| {
            if (@field(style.disabled, key)) @field(result, key) = @field(disabled, key);
            if (@field(style, key)) |value| @field(result, key) = value;
        }
        const step = style.lineStep(@as(u32, self.base.height) + 2, disabled.height);
        result.height = @intCast(style.glyphStep(step) - 2);
        if (style.color) |color| switch (color) {
            .@"default.cursor", .@"default.cursornotselect", .@"default.plain" => if (span.label != null) {
                result.color = color.resolve(self.theme);
            },
            else => result.color = color.resolve(self.theme),
        };
        return result;
    }

    fn get(self: *BodyFonts, spec: model.Font) !*Face {
        var shape = spec;
        if (self.vertical) shape.underline = false;
        for (&self.entries) |*slot| {
            const entry = if (slot.*) |*value| value else break;
            const key = entry.font;
            if (key.files == shape.files and key.height == shape.height and key.bold == shape.bold and key.italic == shape.italic and
                key.underline == shape.underline and key.strike == shape.strike and std.mem.eql(u8, key.name, shape.name))
                return &entry.face;
        }
        var spec_with_fallback = shape;
        if (shape.files) |files|
            spec_with_fallback.name = try files.families(self.arena, shape.name);
        if (!std.mem.eql(u8, shape.name, self.base.name)) spec_with_fallback.fallback = self.base.name;
        const face = try Face.init(self.arena, spec_with_fallback);
        const slot = &self.entries[self.next];
        if (slot.*) |*old| old.face.deinit();
        slot.* = .{ .font = shape, .face = face };
        self.next = (self.next + 1) % self.entries.len;
        return &slot.*.?.face;
    }
};

// SSP advances body rows by the requested pixel height plus two, not by
// the font mapper's variable leading. The native metrics still size masks.
const BodyMetrics = struct {
    fonts: *BodyFonts,
    line_height: u32,
    span: ?u32 = null,

    pub fn forSpan(self: BodyMetrics, index: ?u32) BodyMetrics {
        return .{ .fonts = self.fonts, .line_height = self.line_height, .span = index };
    }

    pub fn measure(self: BodyMetrics, text: Bytes) !u32 {
        const face = try self.fonts.get(self.fonts.font(self.span));
        return face.measure(text);
    }
};

fn layer(spans: []const t.Span, run: model.Run) u2 {
    const index = run.picture orelse return 1;
    return if (spans[index].layout.?.picture.foreground) 2 else 0;
}

fn below(spans: []const t.Span, lhs: model.Run, rhs: model.Run) bool {
    return layer(spans, lhs) < layer(spans, rhs);
}

fn drawBody(arena: Allocator, dst: sm.Bitmap, geo: model.Geometry, opt: Options, theme: *const model.Styles, indent: u32, completion: Bytes) !model.Page {
    if (opt.text.len == 0 and opt.labels.len == 0) return .{};
    var spec = if (opt.input) theme.box else if (opt.disabled) theme.disabled else theme.body;
    if (opt.placeholder) spec.color = theme.placeholder;
    if (opt.font) |name| spec.name = name;
    if (opt.font_height) |height| spec.height = height;
    const vertical = geo.vertical and !opt.input;
    var fonts = BodyFonts{ .arena = arena, .base = spec, .theme = theme, .files = opt.font_files, .vertical = vertical, .spans = opt.spans };
    defer fonts.deinit();
    const metrics: BodyMetrics = .{ .fonts = &fonts, .line_height = flow.lineStep(spec.height) };
    var layout = opt;
    layout.disabled_height = theme.disabled.height;
    layout.canvas = .{ .x = @intCast(dst.width), .y = @intCast(dst.height) };
    const page = try flow.layout(arena, geo, layout, metrics, indent);
    // The hit map consumes this same order: foreground wins, and later
    // elements within a layer win without reordering text during layout.
    if (opt.pictures.len != 0) std.mem.sort(model.Run, page.runs, opt.spans, below);
    const clip = if (opt.input) geo.box else geo.valid;
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    for (page.runs) |run| {
        const link = if (run.label) |i| styles.linkStyle(theme, opt.labels[i], opt.selected == i, if (run.span) |j| opt.spans[j].link_palette else null) else null;
        // A script-supplied fill belongs behind the label. An inherited
        // fill may rely on transforming both background and ink together.
        const over_ink = if (link) |s| !s.script_marker and paint.usesRasterOp(s.decoration) else false;
        if (run.picture) |index| {
            const picture = &opt.spans[index].layout.?.picture;
            if (!over_ink) if (link) |s| paint.marker(dst, run.bounds, clip, s.decoration, vertical, .brush);
            @import("balloon/inline.zig").paint(dst, opt.pictures[index].?, run.bounds, clip, picture.foreground);
            if (link) |s| paint.marker(dst, run.bounds, clip, s.decoration, vertical, if (over_ink) .whole else .frame);
            continue;
        }
        defer _ = scratch.reset(.retain_capacity);
        var font = fonts.font(run.span);
        const face = try fonts.get(font);
        const dy = @divTrunc(@as(i32, font.height) - @as(i32, @intCast(face.line_height)), 2);
        const pos = model.Point{ .x = run.bounds.left, .y = run.bounds.top + dy };
        const mask = try face.paint(scratch.allocator(), run.text);
        const cell = flow.labelCell(run, vertical);
        if (!over_ink) if (link) |s| {
            if (s.explicit_ink or run.span == null or opt.spans[run.span.?].style.color == null) font.color = s.decoration.font.color;
            font.shadow = s.decoration.font.shadow;
            font.shadow_style = s.decoration.font.shadow_style;
            paint.decorate(dst, cell, clip, s.decoration, vertical);
        };
        if (run.span) |index| opt.spans[index].style.effects.apply(&font, theme, run.label != null);
        paint.text(dst, mask, pos, clip, font);
        if (vertical and font.underline) paint.decorate(dst, cell, clip, .{ .underline = true, .pen = font.color }, true);
        if (over_ink) paint.decorate(dst, cell, clip, link.?.decoration, vertical);
    }
    // A suggestion must never add a line to the editor or scroll the
    // caret offscreen. Use the actual shaped draft and post-button clip.
    if (completion.len != 0 and page.runs.len != 0) {
        const last = page.runs[page.runs.len - 1].bounds;
        const x = last.right + 3;
        if (x < clip.right) {
            const face = try fonts.get(spec);
            const preview = try flow.fitSpan(face, completion, @intCast(clip.right - x), false);
            const dy = @divTrunc(@as(i32, spec.height) - @as(i32, @intCast(face.line_height)), 2);
            spec.color = theme.placeholder;
            paint.text(dst, try face.paint(scratch.allocator(), preview), .{ .x = x, .y = last.top + dy }, clip, spec);
        }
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
    return renderPack(io, arena, dir, id, opt, .snapshot);
}

pub const Facing = struct {
    right: ?bool,
    automatic: bool = false,

    pub fn resolve(shell_text: Bytes, ghost_text: Bytes, scope: u32, policy: t.BalloonPosition, right: ?bool) ?Facing {
        return switch (positioning.alignment(shell_text, ghost_text, scope, policy)) {
            .left => .{ .right = false },
            .right => .{ .right = true },
            .center, .bottom => null,
            .none => .{ .right = right, .automatic = true },
        };
    }
};

const Alternate = struct {
    width: u32,
    height: u32,
    offset: model.Point,

    fn probe(loader: *surface.Loader, name: Bytes, fields: *const model.Fields) !Alternate {
        const size = try loader.imageSize(name);
        return .{ .width = size.width, .height = size.height, .offset = try geometry.windowOffset(fields) };
    }
};

fn readSidecar(loader: *surface.Loader, fields: *model.Fields, name: Bytes) !void {
    const sidecar = try std.fmt.allocPrint(loader.arena, "{s}s.txt", .{name[0 .. name.len - 4]});
    if (try loader.textFile(sidecar)) |local| fields.local = (try descriptor.parse(loader.arena, "", local)).local;
}

const Background = struct {
    id: u32,
    candidates: []const Bytes,
    sidecar_loaded: bool = false,
    alternate: ?Alternate = null,

    fn select(loader: *surface.Loader, fields: *model.Fields, scope: u32, requested: u32, input: bool, facing: ?Facing) !Background {
        var background: Background = .{
            .id = requested,
            .candidates = try names.backgrounds(loader.arena, scope, requested, input),
        };
        if (facing) |side| {
            if (!input) try background.face(loader, fields, scope, side);
        }
        return background;
    }

    // Inventory excludes non-regular entries, but an unsafe primary is not
    // missing. Both pixels and metrics must let the loader reject that path.
    fn dialogue(loader: *surface.Loader, fields: *model.Fields, scope: u32, requested: u32, fallbacks: []const u32, facing: ?Facing, count: ?*u32) !Background {
        const primary = try select(loader, fields, scope, requested, false, facing);
        const present = try loader.firstRootName(primary.candidates) != null;
        if (present and count == null) return primary;
        const inventory = try names.inventory(loader, scope, requested, fallbacks);
        if (count) |out| out.* = inventory.count;
        if (present) return primary;
        return select(loader, fields, scope, inventory.selected orelse return error.BalloonNotFound, false, facing);
    }

    // An automatic preference applies only to a left/right pair. Check the
    // image-specific geometry before decoding or laying out either bitmap.
    fn face(self: *Background, loader: *surface.Loader, fields: *model.Fields, scope: u32, facing: Facing) !void {
        const flip = if (facing.right) |right| (self.id % 2 == 1) != right else false;
        if (!flip and !facing.automatic) return;
        const paired = try names.backgrounds(loader.arena, scope, self.id ^ 1, false);
        const next = try loader.firstRootName(paired) orelse return;
        if (facing.automatic) {
            if (try loader.firstRootName(self.candidates)) |original| {
                try readSidecar(loader, fields, original);
                self.sidecar_loaded = true;
                if (geometry.position(fields) != .side) return;
                var alternative: model.Fields = .{ .base = fields.base };
                try readSidecar(loader, &alternative, next);
                if (geometry.position(&alternative) != .side) return;
                // Retain the other side's placement data, not a second bitmap.
                self.alternate = Alternate.probe(loader, if (flip) original else next, if (flip) fields else &alternative) catch |err| switch (err) {
                    error.FileNotFound, error.InvalidImageSize, error.InvalidPng, error.InvalidBalloonCoordinate => null,
                    else => return err,
                };
                if (flip) fields.local = alternative.local;
            }
        }
        if (flip) {
            self.candidates = paired;
            self.id ^= 1;
        }
    }
};

pub const Body = struct {
    count: u32,
    id: u32,
    width: u32,
    height: u32,
    geometry: model.Geometry,
    font: model.Font,
};

/// The VM can query layout before the first UI frame, including headless.
/// Follow the renderer's directional and missing-ID choices, reading only
/// PNG headers and the selected descriptor, never decoding a second bitmap.
pub fn describeBody(io: Io, arena: Allocator, dir: Bytes, scope: u32, requested: u32, fallbacks: []const u32, facing: ?Facing) !Body {
    if (dir.len == 0) return .{
        .count = 1,
        .id = requested,
        .width = plain_width,
        .height = plain_height,
        .geometry = try plainGeometry(),
        .font = plain_body,
    };
    var loader = try surface.Loader.open(io, arena, dir);
    defer loader.close();
    const base = try loader.textFile("descript.txt") orelse return error.MissingBalloonDescriptor;
    var fields = try descriptor.parse(arena, base, "");
    var count: u32 = undefined;
    const bg = try Background.dialogue(&loader, &fields, scope, requested, fallbacks, facing, &count);
    const name = try loader.firstRootName(bg.candidates) orelse return error.BalloonNotFound;
    if (!bg.sidecar_loaded) try readSidecar(&loader, &fields, name);
    const size = try loader.imageSize(name);
    return .{
        .count = count,
        .id = bg.id,
        .width = size.width,
        .height = size.height,
        .geometry = try geometry.resolve(&fields, size.width, size.height, null),
        .font = (try styles.resolve(&fields, .{})).body,
    };
}

pub fn renderFacing(io: Io, arena: Allocator, dir: Bytes, requested: u32, fallbacks: []const u32, opt: Options, facing: ?Facing) !Result {
    return renderPack(io, arena, dir, requested, opt, .{ .dialogue = .{ .facing = facing, .fallbacks = fallbacks } });
}

/// A live single-line editor can request arbitrary balloonc IDs. This is a
/// skin override, not a change of input mode (not even for balloonc5).
pub fn renderEditor(io: Io, arena: Allocator, dir: Bytes, actor: *const t.Actor) !Result {
    const editor = actor.editor.?;
    const completion = std.mem.trimEnd(u8, actor.text[editor.completion_start..editor.field_start], "\n");
    return renderPack(io, arena, dir, 3, .{
        .input = true,
        .text = actor.text[editor.field_start..],
        .placeholder = editor.placeholder,
        .scroll = std.math.maxInt(u32),
    }, .{ .editor = .{ .skin = editor.skin, .completion = completion } });
}

const RenderMode = union(enum) {
    snapshot,
    dialogue: struct { facing: ?Facing, fallbacks: []const u32 },
    editor: struct { skin: u32, completion: Bytes },
};

fn renderPack(io: Io, arena: Allocator, dir: Bytes, requested: u32, opt: Options, mode: RenderMode) !Result {
    try validate(requested, opt);
    var loader = try surface.Loader.open(io, arena, dir);
    defer loader.close();
    const base = try loader.textFile("descript.txt") orelse return error.MissingBalloonDescriptor;
    var fields = try descriptor.parse(arena, base, "");
    loader.alpha = surface.alphaMode(fields.get("use_self_alpha") orelse "0");
    loader.paint_black = descriptor.boolean(fields.get("paint_transparent_region_black"), loader.alpha == .key);
    var editor_names: [2]Bytes = undefined;
    const background: Background = switch (mode) {
        .snapshot => try Background.select(&loader, &fields, opt.scope, requested, opt.input, null),
        .dialogue => |live| try Background.dialogue(&loader, &fields, opt.scope, requested, live.fallbacks, live.facing, null),
        .editor => |editor| blk: {
            editor_names = .{ try arena.print("balloonc{d}.png", .{editor.skin}), "balloonc0.png" };
            break :blk .{ .id = requested, .candidates = &editor_names };
        },
    };
    const id = background.id;
    const bg = try loader.firstImage(background.candidates) orelse return error.BalloonNotFound;
    if (!background.sidecar_loaded) try readSidecar(&loader, &fields, bg.name);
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
    var buttons: Buttons = .{};
    if (opt.input) {
        if (fallback) {
            geo.box = geo.valid;
            theme.box = theme.body;
        }
        if (id == 5) theme.box.height = theme.body.height;
        buttons = try parts.buttons(dst, &geo.box, id, opt);
        paint.fill(dst, geo.box, theme.box_background);
    }
    const marker = if (opt.marker) try parts.get(.marker, 0, true) else null;
    const indent = if (marker) |icon| (if (geo.vertical) icon.height else icon.width) + 2 else 0;
    const page = try drawBody(arena, dst, geo, opt, &theme, indent, if (mode == .editor) mode.editor.completion else "");
    if (marker) |icon| {
        var pos = geo.origin;
        if (geo.vertical) pos.x -= @intCast(icon.width);
        if (page.first == 0) paint.image(dst, icon, pos, parts.outside);
    }
    if (opt.up or page.first != 0) try parts.draw(dst, .arrow_up, 0, geo.arrow[0], opt.up);
    if (opt.down or page.first + page.visible < page.lines) try parts.draw(dst, .arrow_down, 0, geo.arrow[1], opt.down);
    if (opt.wait) try parts.draw(dst, .wait, 0, geo.wait, !opt.optional_wait);
    if (opt.online) |frame| {
        if (try parts.online(frame, opt.optional_online)) |icon| {
            paint.image(dst, icon, geo.online, parts.outside);
        } else onlineIndicator(dst, geo.online);
    }
    if (opt.sender) |sender| {
        try parts.draw(dst, .sstp, 0, geo.sstp, false);
        try caption(arena, dst, geo, theme.sender, sender, false);
    }
    if (opt.number) |number| try caption(arena, dst, geo, theme.number, number, true);
    return .{
        .canvas = .{ .bitmap = dst },
        .asset = bg.name,
        .scope = opt.scope,
        .id = id,
        .input = opt.input,
        .geometry = geo,
        .page = page,
        .buttons = buttons,
        .editor_height = if (mode == .editor) dst.height else 0,
        .alternate = background.alternate,
    };
}

fn onlineIndicator(dst: sm.Bitmap, p: model.Point) void {
    paint.fill(dst, .{ .left = p.x, .top = p.y, .right = p.x +| 7, .bottom = p.y +| 7 }, .{ .r = 0, .g = 148, .b = 94 });
}

const plain_width = 320;
const plain_height = 160;
const plain_body = model.Font{
    // Windows without the Japanese language pack needs a CJK fallback.
    .name = if (@import("builtin").os.tag == .windows)
        "ＭＳ ゴシック,MS Gothic,Yu Gothic UI,Meiryo,Microsoft YaHei UI,Microsoft YaHei,Noto Sans CJK JP,Noto Sans CJK SC,SimSun,Segoe UI"
    else
        "sans-serif",
    .height = 16,
    .color = .{ .r = 32, .g = 36, .b = 43 },
};

fn plainGeometry() !model.Geometry {
    var geo = try geometry.resolve(&.{}, plain_width, plain_height, null);
    geo.valid.left = geo.origin.x;
    geo.valid.top = geo.origin.y;
    geo.valid.right -= geo.origin.x;
    geo.wrap = geo.valid.right;
    geo.box = geo.valid;
    geo.sender = .{ .x = geo.valid.left, .y = geo.valid.bottom };
    geo.sender_end = plain_width / 2;
    geo.number = .{ .x = geo.valid.right, .y = geo.valid.bottom };
    return geo;
}

/// Resident text surface when no Balloon pack is installed. Use the same
/// text flow and page metadata as installed Balloons, including link hits.
pub fn plain(arena: Allocator, id: u32, opt: Options) !Result {
    try validate(id, opt);
    const dst = try sm.Bitmap.init(arena, plain_width, plain_height);
    const ink = plain_body.color;
    const paper = model.Color{ .r = 255, .g = 254, .b = 248 };
    const blue = model.Color{ .r = 20, .g = 73, .b = 156 };
    const green = model.Color{ .r = 0, .g = 99, .b = 76 };
    @memset(dst.pixels, .{ .r = ink.r, .g = ink.g, .b = ink.b, .a = 255 });
    paint.fill(dst, .{ .left = 1, .top = 1, .right = @intCast(dst.width - 1), .bottom = @intCast(dst.height - 1) }, paper);
    const geo = try plainGeometry();
    const body = plain_body;
    const selected = model.Decoration{ .square = true, .pen = blue, .brush = blue, .font = .{ .color = paper }, .unboxed_ink = blue };
    const theme = model.Styles{
        .body = body,
        .disabled = .{ .name = body.name, .height = body.height, .color = .{ .r = 181, .g = 181, .b = 180 } },
        .box = body,
        .choice = .{ .font = .{ .color = blue }, .pen = blue, .underline = true },
        .anchor = .{ .font = .{ .color = green }, .pen = green, .underline = true },
        .visited = .{ .font = .{ .color = ink }, .pen = ink, .underline = true },
        .selected = selected,
        .hovered = selected,
    };
    const page = try drawBody(arena, dst, geo, opt, &theme, if (opt.marker) 12 else 0, "");
    if (opt.marker and page.first == 0) {
        const x = geo.origin.x;
        const y = geo.origin.y + 5;
        paint.fill(dst, .{ .left = x, .top = y, .right = x + 6, .bottom = y + 6 }, ink);
    }
    if (opt.wait) {
        const p = geo.wait;
        paint.fill(dst, .{ .left = p.x, .top = p.y, .right = p.x + 7, .bottom = p.y + 7 }, blue);
    }
    const small = model.Font{ .name = body.name, .height = 10, .color = ink };
    if (opt.sender) |sender| try caption(arena, dst, geo, small, sender, false);
    if (opt.number) |number| try caption(arena, dst, geo, small, number, true);
    if (opt.online != null) onlineIndicator(dst, geo.online);
    return .{ .canvas = .{ .bitmap = dst }, .asset = "", .scope = opt.scope, .id = id, .input = opt.input, .geometry = geo, .page = page };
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

test "script typography renders raised and lowered links, descriptor disable, relative heights and scoped colors" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var p = @import("player.zig").Player.init(std.testing.allocator, 0, null);
    defer p.deinit();
    try p.start(
        \\\_qX\f[sup,true]\q[2,high]\f[sup,default]\f[sub,1]\q[2,low]\f[default]Y\n\f[disable]M\f[bold,default]\f[color,100%,50%,0%]M\f[default]\f[height,150%]\f[height,+3]M
    , false, 0);
    try std.testing.expect((try p.step(0)).? == .finished);
    const actor = (try p.actors(a))[0];
    const geo = try geometry.resolve(&.{}, 320, 150, null);
    const dst = try sm.Bitmap.init(a, 320, 150);
    @memset(dst.pixels, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    const page = drawBody(a, dst, geo, .{
        .text = actor.text,
        .spans = actor.spans,
        .labels = &.{ .{ .text = "2" }, .{ .text = "2" } },
    }, &.{
        .body = .{ .height = 24 },
        .disabled = .{ .height = 18, .bold = true, .color = .{ .b = 191 } },
    }, 0, "") catch |err| switch (@as(anyerror, err)) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expectEqual(7, page.runs.len);
    const up = page.runs[1];
    const down = page.runs[2];
    try std.testing.expectEqual(0, up.label);
    try std.testing.expectEqual(1, down.label);
    try std.testing.expect(up.bounds.top < down.bounds.top);
    try std.testing.expect(up.bounds.height() < page.runs[0].bounds.height());
    try std.testing.expectEqual(up.bounds.height(), down.bounds.height());
    try std.testing.expectEqual(26, page.runs[3].bounds.height());
    try std.testing.expectEqual(20, page.runs[4].bounds.height());
    try std.testing.expectEqual(41, page.runs[6].bounds.height());
    for (page.runs[4..6], [_]model.Color{ .{ .b = 191 }, .{ .r = 255, .g = 128 } }) |run, expected| {
        var ink = false;
        for (@intCast(run.bounds.top)..@intCast(run.bounds.bottom)) |y| {
            for (@intCast(run.bounds.left)..@intCast(run.bounds.right)) |x| {
                const pixel = dst.at(@intCast(x), @intCast(y));
                if (pixel.a != 0 and pixel.r == expected.r and pixel.g == expected.g and pixel.b == expected.b) ink = true;
            }
        }
        try std.testing.expect(ink);
    }
}

test "inline styled text uses the same native metrics and ink as an equivalent body font" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const geo = try geometry.resolve(&.{}, 180, 80, null);
    const actual = try sm.Bitmap.init(a, 180, 80);
    const expected = try sm.Bitmap.init(a, 180, 80);
    const clear = sm.Pixel{ .r = 0, .g = 0, .b = 0, .a = 0 };
    @memset(actual.pixels, clear);
    @memset(expected.pixels, clear);
    const text = "Agあ";
    const page = drawBody(a, actual, geo, .{
        .text = text,
        .spans = &.{.{ .start = 0, .end = text.len, .style = .{
            .name = "serif",
            .height = 22,
            .color = .{ .rgb = 0xc3185b },
            .bold = true,
            .italic = true,
            .underline = true,
            .strike = true,
        } }},
    }, &.{}, 0, "") catch |err| switch (@as(anyerror, err)) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    const ref = try drawBody(a, expected, geo, .{ .text = text }, &.{ .body = .{
        .name = "serif",
        .height = 22,
        .color = .{ .r = 0xc3, .g = 0x18, .b = 0x5b },
        .bold = true,
        .italic = true,
        .underline = true,
        .strike = true,
    } }, 0, "");
    try std.testing.expectEqual(1, page.runs.len);
    try std.testing.expectEqual(1, ref.runs.len);
    try std.testing.expectEqual(ref.runs[0].bounds, page.runs[0].bounds);
    try std.testing.expectEqualSlices(sm.Pixel, expected.pixels, actual.pixels);
}

test "script font effects reach clipped native glyphs and reset independently" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var player = @import("player.zig").Player.init(std.testing.allocator, 0, null);
    defer player.deinit();
    var geo = try geometry.resolve(&.{}, 80, 64, null);
    geo.valid.right = geo.origin.x + 13;
    geo.valid.bottom = geo.origin.y + 19;
    const dst = try sm.Bitmap.init(a, 80, 64);
    const ref = try sm.Bitmap.init(a, 80, 64);
    const clear = sm.Pixel{ .r = 0, .g = 0, .b = 0, .a = 0 };
    const red: model.Color = .{ .r = 255 };
    const theme: model.Styles = .{
        .body = .{ .height = 24, .shadow = red, .outline = true },
        .disabled = .{ .height = 24, .shadow = .{ .g = 128 }, .shadow_style = .outline },
    };
    const Case = struct { script: Bytes, want: model.Font };
    for ([_]Case{
        .{ .script = "\\f[shadowcolor,#1aE]\\f[shadowstyle,outline]\\f[outline,1]", .want = .{
            .height = 24,
            .shadow = .{ .r = 17, .g = 170, .b = 238 },
            .shadow_style = .outline,
            .outline = true,
        } },
        .{ .script = "\\f[shadowcolor,50%,100%,0%]\\f[shadowcolor,300,5,0]\\f[outline,false]", .want = .{
            .height = 24,
            .shadow = .{ .r = 128, .g = 255 },
        } },
        .{ .script = "\\f[shadowcolor,none]\\f[outline,disable]", .want = .{ .height = 24 } },
        .{ .script = "\\f[disable]\\f[shadowstyle,offset]\\f[outline,default]", .want = .{
            .height = 24,
            .shadow = .{ .g = 128 },
            .outline = true,
        } },
        .{ .script = "\\f[shadowcolor,none]\\f[shadowstyle,outline]\\f[outline,0]\\f[shadowstyle,default]\\f[shadowcolor,default]", .want = .{
            .height = 24,
            .shadow = red,
        } },
        .{ .script = "\\f[shadowcolor,blue]\\f[outline,0]\\f[default]", .want = theme.body },
    }) |case| {
        @memset(dst.pixels, clear);
        @memset(ref.pixels, clear);
        try player.start(try std.fmt.allocPrint(a, "\\_q{s}W", .{case.script}), false, 0);
        try std.testing.expect((try player.step(0)).? == .finished);
        const actor = (try player.actors(a))[0];
        const page = drawBody(a, dst, geo, .{ .text = actor.text, .spans = actor.spans }, &theme, 0, "") catch |err| switch (@as(anyerror, err)) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };
        const expected = try drawBody(a, ref, geo, .{ .text = "W" }, &.{ .body = case.want }, 0, "");
        try std.testing.expectEqual(expected.runs[0].bounds, page.runs[0].bounds);
        try std.testing.expectEqualSlices(sm.Pixel, ref.pixels, dst.pixels);
        var ink = false;
        for (dst.pixels, 0..) |pixel, i| {
            if (pixel.a == 0) continue;
            ink = true;
            try std.testing.expect(i % dst.width < geo.valid.right and i / dst.width < geo.valid.bottom);
        }
        try std.testing.expect(ink);
    }
}

test "inline plain balloon highlights the selected anchor without moving surrounding text" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var opt: Options = .{
        .text = "前Go後",
        .labels = &.{.{ .text = "Go", .kind = .anchor }},
        .spans = &.{.{ .start = 3, .end = 5, .label = 0 }},
    };
    const normal = plain(a, 0, opt) catch |err| switch (@as(anyerror, err)) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    opt.selected = 0;
    const hovered = try plain(a, 0, opt);
    try std.testing.expectEqual(3, normal.page.runs.len);
    try std.testing.expectEqual(3, hovered.page.runs.len);
    try std.testing.expectEqual(@as(?u32, 0), normal.page.runs[1].label);
    const rect = normal.page.runs[1].bounds;
    try std.testing.expectEqual(rect, hovered.page.runs[1].bounds);
    try std.testing.expectEqual(normal.page.runs[2].bounds, hovered.page.runs[2].bounds);
    const x: u32 = @intCast(rect.left);
    const y: u32 = @intCast(rect.top);
    try std.testing.expect(!std.meta.eql(normal.canvas.bitmap.at(x, y).*, hovered.canvas.bitmap.at(x, y).*));
}

test "Balloon fallback preserves unsafe primary errors for metrics and pixels on either side" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\n" });
    const bitmap = try sm.Bitmap.init(a, 88, 60);
    const ink = sm.Pixel{ .r = 16, .g = 32, .b = 64, .a = 255 };
    @memset(bitmap.pixels, ink);
    const data = try @import("surface/png.zig").encode(a, bitmap);
    try tmp.dir.writeFile(io, .{ .sub_path = "balloons2.png", .data = data });
    try tmp.dir.createDirPath(io, "balloons6.png");
    try tmp.dir.createDirPath(io, "balloons9.png");
    for ([_][]const u32{ &.{}, &.{2} }) |fallbacks| {
        for ([_]u32{ 6, 8 }, [_]Facing{ .{ .right = false }, .{ .right = true } }) |requested, facing| {
            try std.testing.expectError(error.UnsafeShellPath, renderFacing(io, a, path, requested, fallbacks, .{}, facing));
            try std.testing.expectError(error.UnsafeShellPath, describeBody(io, a, path, 0, requested, fallbacks, facing));
        }
    }

    // Missing is distinct from unsafe: a lone reverse image still wins the
    // requested pair or the first fallback pair before image 2.
    try tmp.dir.writeFile(io, .{ .sub_path = "balloons5.png", .data = data });
    for ([_]u32{ 4, 10 }) |requested| {
        const painted = try renderFacing(io, a, path, requested, &.{ 4, 2 }, .{}, null);
        const measured = try describeBody(io, a, path, 0, requested, &.{ 4, 2 }, null);
        try std.testing.expectEqual(5, painted.id);
        try std.testing.expectEqual(ink, painted.canvas.bitmap.at(0, 0).*);
        try std.testing.expectEqual(5, measured.id);
        try std.testing.expectEqual(2, measured.count);
    }
}

test "inline wait permits a missing icon only for live playback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = std.testing.io;
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bitmap = try sm.Bitmap.init(a, 80, 60);
    const white = sm.Pixel{ .r = 255, .g = 255, .b = 255, .a = 255 };
    @memset(bitmap.pixels, white);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloons0.png", .data = try @import("surface/png.zig").encode(a, bitmap) });
    try std.testing.expectError(error.BalloonPartNotFound, render(io, a, path, 0, .{ .wait = true }));
    const result = try render(io, a, path, 0, .{ .wait = true, .optional_wait = true });
    try std.testing.expectEqual(white, result.canvas.bitmap.at(20, 30).*);
}

test {
    _ = @import("balloon/test.zig");
    _ = @import("balloon/windows_font.zig");
    _ = @import("balloon/linux_font.zig");
}
