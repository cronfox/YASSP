//! A snapshot of an unpacked Balloon. All strings are literal, not commands.
const std = @import("std");
const surface = @import("surface.zig");
const sm = @import("surface/model.zig");
const t = @import("live_types.zig");
const Face = @import("balloon/font.zig").Face;
const positioning = @import("balloon/positioning.zig");
const paint = @import("balloon/paint.zig");
const Overlays = @import("balloon/overlays.zig");
const FontFiles = @import("balloon/font_files.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;

pub const model = @import("balloon/model.zig");
pub const descriptor = @import("balloon/descriptor.zig");
pub const geometry = @import("balloon/geometry.zig");
pub const styles = @import("balloon/styles.zig");
pub const names = @import("balloon/names.zig");
pub const flow = @import("balloon/flow.zig");
const clusters = @import("balloon/clusters.zig");
pub const Options = model.Options;
pub const max_text = 64 * 1024;
// Positioned graphics include a three-byte object marker per cursor move.
// Ordinary dialogue, captions and editor drafts retain the smaller budget.
pub const max_positioned_text = 384 * 1024;
pub const max_spans = 128 * 1024;

pub const slider = @import("balloon/slider.zig");
pub const Buttons = struct {
    ok: ?model.Rect = null,
    cancel: ?model.Rect = null,
    mode: ?model.Rect = null,
    arrows: [2]?model.Rect = .{ null, null },
    editor_arrows: [2]?model.Rect = .{ null, null },
    slider: ?slider.Track = null,
};

pub const EditorPage = struct { first: u32, visible: u32, lines: u32 };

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
    editor_page: ?EditorPage = null,
    alternate: ?Alternate = null,
    online_after_ms: ?u32 = null,
    // Only an outlying decoration changes the canvas. Placement still uses
    // the original image, not the decoration's bounding rectangle.
    body_size: ?model.Point = null,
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
    if (opt.spans.len > max_spans) return error.TooManySpans;
    var remaining: usize = max_text;
    if (!opt.input and opt.text.len > max_text) {
        for (opt.spans) |*span| {
            if (span.layout != null and span.layout.? == .position) {
                remaining = max_positioned_text;
                break;
            }
        }
    }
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
        for (opt.spans) |*span| {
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

    fn load(self: Parts, list: []const Bytes, required: bool) !?sm.Bitmap {
        const found = self.loader.firstImage(list) catch |err| switch (err) {
            error.InvalidPng, error.InvalidImageSize, error.UnsupportedAnimatedPng, error.ImageBudgetExceeded, error.EndOfStream, error.UnexpectedEndOfFile, error.FileTooBig, error.AccessDenied, error.PermissionDenied, error.UnsafeShellPath, error.TooManyShellFiles, error.InputOutput => if (required) return err else return null,
            else => return err,
        };
        if (found) |item| return item.bitmap;
        if (required) return error.BalloonPartNotFound;
        return null;
    }

    fn get(self: Parts, kind: model.Part, frame: u32, required: bool) !?sm.Bitmap {
        return self.load(try names.parts(self.loader.arena, self.fields, self.scope, kind, frame), required);
    }

    fn online(self: Parts, opt: Options, after: *?u32) !?sm.Bitmap {
        const elapsed = opt.online_elapsed_ms orelse return self.get(.online, opt.online.?, !opt.optional_online);
        const next = @import("balloon/online.zig").select(self.loader, self.fields, self.scope, elapsed) catch |err| switch (err) {
            error.UnsafeShellPath, error.TooManyShellFiles, error.AccessDenied, error.PermissionDenied => return null,
            else => return err,
        } orelse return null;
        after.* = next.after_ms;
        return self.load(&.{next.path}, false);
    }

    fn buttons(self: Parts, dst: sm.Bitmap, box: *model.Rect, id: u32, opt: Options, live: ?bool) !Buttons {
        var hits: Buttons = .{};
        var right = box.right;
        var top = box.bottom;
        inline for (.{ "cancel", "ok", "mode" }) |button| {
            const pressed = opt.pressed != null and std.mem.eql(u8, @tagName(opt.pressed.?), button);
            const enabled = !std.mem.eql(u8, button, "mode") or (live orelse true);
            const down = if (enabled and pressed) try self.get(@field(model.Part, button ++ "_down"), 0, live == null) else null;
            if (if (enabled) down orelse try self.get(@field(model.Part, button ++ "_up"), 0, false) else null) |image| {
                right -= @intCast(image.width);
                const y = box.bottom - @as(i32, @intCast(image.height));
                paint.image(dst, image, .{ .x = right, .y = y }, self.outside);
                @field(hits, button) = .{ .left = right, .right = right + @as(i32, @intCast(image.width)), .top = y, .bottom = box.bottom };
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

    const Entry = struct {
        font: model.Font,
        face: Face,
        // Solid strips repeat one glyph. Cache the shaped width by length
        // on the resolved face, independent of the strip's color.
        block_widths: [32]?u32 = @splat(null),

        fn blockWidth(self: *Entry, text: Bytes) !u32 {
            const count = text.len / "█".len;
            if (count > self.block_widths.len) return self.face.measure(text);
            const cached = &self.block_widths[count - 1];
            if (cached.* == null) cached.* = try self.face.measure(text);
            return cached.*.?;
        }
    };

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

    fn get(self: *BodyFonts, spec: model.Font) !*Entry {
        var shape = spec;
        shape.vertical = self.vertical;
        if (self.vertical) shape.underline = false;
        for (&self.entries) |*slot| {
            const entry = if (slot.*) |*value| value else break;
            const key = entry.font;
            if (key.files == shape.files and key.height == shape.height and key.bold == shape.bold and key.italic == shape.italic and
                key.underline == shape.underline and key.strike == shape.strike and std.mem.eql(u8, key.name, shape.name))
                return entry;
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
        return &slot.*.?;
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
        const entry = try self.fonts.get(self.fonts.font(self.span));
        return entry.face.measure(text);
    }

    const Block = struct { color: model.Color, width: u32 };

    // Links and decorated glyphs still need the native mask and marker path.
    pub fn blockRun(self: BodyMetrics, index: ?u32, text: Bytes) !?Block {
        var font = self.fonts.font(index);
        if (index) |i| {
            const span = &self.fonts.spans[i];
            if (span.label != null or span.style.baseline != .normal) return null;
            span.style.effects.apply(&font, self.fonts.theme, false);
        }
        if (font.bold or font.italic or font.underline or font.strike or font.shadow != null or font.outline) return null;
        const entry = try self.fonts.get(font);
        return .{ .color = font.color, .width = try entry.blockWidth(text) };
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
    if (opt.pictures.len != 0 or opt.inline_marker != null) std.mem.sort(model.Run, page.runs, opt.spans, below);
    const body_clip = if (opt.input) geo.box else geo.valid;
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    for (page.runs) |run| {
        const clip = page.runClip(run, opt.spans, body_clip);
        if (run.block_color) |color| {
            if (paint.intersect(run.bounds, clip)) |rect| paint.fill(dst, rect, color);
            continue;
        }
        const link = if (run.label) |i| styles.linkStyle(theme, opt.labels[i], opt.selected == i, if (run.span) |j| opt.spans[j].link_palette else null) else null;
        // A script-supplied fill belongs behind the label. An inherited
        // fill may rely on transforming both background and ink together.
        const over_ink = if (link) |s| !s.script_marker and paint.usesRasterOp(s.decoration) else false;
        if (run.picture) |index| {
            const picture = &opt.spans[index].layout.?.picture;
            if (!over_ink) if (link) |s| paint.marker(dst, run.bounds, clip, s.decoration, vertical, .brush);
            const artwork = if (picture.balloon_marker) opt.inline_marker.? else opt.pictures[index].?;
            @import("balloon/inline.zig").paint(dst, artwork, run.bounds, clip, if (picture.balloon_marker) opt.marker_outside else picture.foreground);
            if (link) |s| paint.marker(dst, run.bounds, clip, s.decoration, vertical, if (over_ink) .whole else .frame);
            continue;
        }
        defer _ = scratch.reset(.retain_capacity);
        var font = fonts.font(run.span);
        const face = &(try fonts.get(font)).face;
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
        if (vertical and font.underline and (link == null or (!link.?.decoration.underline and !link.?.decoration.square)))
            paint.decorate(dst, cell, clip, .{ .underline = true, .pen = font.color }, true);
        if (over_ink) paint.decorate(dst, cell, clip, link.?.decoration, vertical);
    }
    // A suggestion must never add a line to the editor or scroll the
    // caret offscreen. Use the actual shaped draft and post-button clip.
    if (completion.len != 0 and page.runs.len != 0) {
        const clip = body_clip;
        const last = page.runs[page.runs.len - 1].bounds;
        const x = last.right + 3;
        if (x < clip.right) {
            const face = &(try fonts.get(spec)).face;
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
    var font = spec;
    font.vertical = geo.vertical;
    var face = try Face.init(arena, font);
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
        const n: i32 = @intCast(clusters.count(text));
        pos.y = try std.math.sub(i32, pos.y, try std.math.mul(i32, step, n));
    } else clip.bottom = @min(clip.bottom, geo.sender_end);
    var at: usize = 0;
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    while (clusters.next(text, &at)) |glyph| : (pos.y += step) {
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
    limit: bool,

    fn probe(loader: *surface.Loader, name: Bytes, fields: *const model.Fields) !Alternate {
        const size = try loader.imageSize(name);
        return .{ .width = size.width, .height = size.height, .offset = try geometry.windowOffset(fields), .limit = geometry.windowLimit(fields) };
    }
};

fn readSidecar(loader: *surface.Loader, fields: *model.Fields, name: Bytes) !void {
    const sidecar = try std.fmt.allocPrint(loader.arena, "{s}s.txt", .{name[0 .. name.len - 4]});
    if (try loader.balloonText(sidecar)) |local| fields.local = (try descriptor.parse(loader.arena, "", local)).local;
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

    fn sideHeights(loader: *surface.Loader, scope: u32) ![2]?u32 {
        const left = try names.backgrounds(loader.arena, scope, 0, false);
        const right = try names.backgrounds(loader.arena, scope, 1, false);
        // A single default serves both sides before falling back to the
        // next speaker. Read headers only; these are not requested images.
        for (left, right) |l, r| {
            var heights: [2]?u32 = .{ null, null };
            for ([_]Bytes{ l, r }, &heights) |name, *height| {
                if (try loader.pairedImage(&.{name}) == null) continue;
                const size = loader.imageSize(name) catch |err| switch (err) {
                    error.FileNotFound, error.InvalidImageSize, error.InvalidPng, error.UnsafeShellPath, error.PermissionDenied, error.AccessDenied, error.FileTooBig => continue,
                    else => return err,
                };
                height.* = size.height;
            }
            if (heights[0] != null or heights[1] != null) return heights;
        }
        return .{ null, null };
    }

    // Only the selected picture's definition is authoritative. An unusable
    // opposite definition must not prevent drawing this side of the pair.
    fn probeSidecar(loader: *surface.Loader, fields: *model.Fields, name: Bytes) !bool {
        readSidecar(loader, fields, name) catch |err| switch (err) {
            error.InvalidBalloonDescriptor,
            error.TooManyBalloonFields,
            error.UnsafeBalloonPath,
            error.InvalidUtf8,
            error.InvalidEncoding,
            error.UnsupportedCharset,
            error.FileTooBig,
            error.UnsafeShellPath,
            error.AccessDenied,
            error.PermissionDenied,
            => return false,
            else => return err,
        };
        return true;
    }

    // An automatic preference applies only to a left/right pair. Check the
    // image-specific geometry before decoding or laying out either bitmap.
    fn face(self: *Background, loader: *surface.Loader, fields: *model.Fields, scope: u32, facing: Facing) !void {
        const flip = if (facing.right) |right| (self.id % 2 == 1) != right else false;
        if (!flip and !facing.automatic) return;
        const paired = try names.backgrounds(loader.arena, scope, self.id ^ 1, false);
        const next = (if (facing.automatic) try loader.pairedImage(paired) else try loader.firstRootName(paired)) orelse return;
        if (facing.automatic) {
            if (try loader.firstRootName(self.candidates)) |original| {
                if (flip) {
                    if (!try probeSidecar(loader, fields, original)) {
                        self.candidates = paired;
                        self.id ^= 1;
                        return;
                    }
                } else try readSidecar(loader, fields, original);
                self.sidecar_loaded = true;
                if (geometry.position(fields) != .side) return;
                var alternative: model.Fields = .{ .base = fields.base };
                if (!try probeSidecar(loader, &alternative, next)) return;
                if (geometry.position(&alternative) != .side) return;
                // Retain the other side's placement data, not a second bitmap.
                self.alternate = Alternate.probe(loader, if (flip) original else next, if (flip) fields else &alternative) catch |err| switch (err) {
                    error.FileNotFound, error.InvalidImageSize, error.InvalidPng, error.InvalidBalloonCoordinate, error.UnsafeShellPath, error.PermissionDenied, error.AccessDenied, error.FileTooBig => null,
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
    const base = try loader.balloonText("descript.txt") orelse return error.MissingBalloonDescriptor;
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

/// A skin override never changes the editing mode. Only a multiline editor
/// can fall back to the speaking character's current dialogue background.
pub fn renderEditor(io: Io, arena: Allocator, dir: Bytes, actor: *const t.Actor, facing: ?Facing, online_elapsed_ms: u64, plain_question: *bool) !Result {
    const editor = actor.editor.?;
    const completion = std.mem.trimEnd(u8, actor.text[editor.completion_start..editor.field_start], "\n");
    return renderPack(io, arena, dir, if (editor.multiline) 5 else 3, .{
        .scope = actor.scope,
        .input = true,
        .text = actor.text[editor.field_start..],
        .placeholder = editor.placeholder,
        .pressed = editor.pressed,
        .scroll = editor.scroll,
        .sender = actor.balloon_sender,
        .number = actor.balloon_number,
        .online = if (actor.online) 0 else null,
        .online_elapsed_ms = if (actor.online) online_elapsed_ms else null,
        .optional_online = true,
    }, .{ .editor = .{ .actor = actor, .facing = facing, .completion = completion, .plain_question = plain_question } });
}

const RenderMode = union(enum) {
    snapshot,
    dialogue: struct { facing: ?Facing, fallbacks: []const u32 },
    editor: struct { actor: *const t.Actor, facing: ?Facing, completion: Bytes, plain_question: *bool },
};

fn renderPack(io: Io, arena: Allocator, dir: Bytes, requested: u32, options: Options, mode: RenderMode) !Result {
    var opt = options;
    try validate(requested, opt);
    var loader = try surface.Loader.open(io, arena, dir);
    defer loader.close();
    const base = try loader.balloonText("descript.txt") orelse return error.MissingBalloonDescriptor;
    var fields = try descriptor.parse(arena, base, "");
    loader.alpha = surface.alphaMode(fields.get("use_self_alpha") orelse "0");
    loader.paint_black = descriptor.boolean(fields.get("paint_transparent_region_black"), loader.alpha == .key);
    var editor_names: [2]Bytes = undefined;
    const background: Background = switch (mode) {
        .snapshot => try Background.select(&loader, &fields, opt.scope, requested, opt.input, null),
        .dialogue => |live| try Background.dialogue(&loader, &fields, opt.scope, requested, live.fallbacks, live.facing, null),
        .editor => |editor| blk: {
            const actor = editor.actor;
            editor_names = .{ try arena.print("balloonc{d}.png", .{actor.editor.?.skin}), "balloonc0.png" };
            if (actor.editor.?.multiline and try loader.firstRootName(editor_names[0..1]) == null) {
                break :blk try Background.dialogue(&loader, &fields, actor.scope, @intCast(@max(0, actor.balloon)), actor.balloon_fallbacks, editor.facing, null);
            }
            break :blk .{ .id = requested, .candidates = &editor_names };
        },
    };
    const id = background.id;
    const bg = try loader.firstImage(background.candidates) orelse return error.BalloonNotFound;
    if (!background.sidecar_loaded) try readSidecar(&loader, &fields, bg.name);
    const dst = bg.bitmap;
    // This is now the mutable output, never a source in the overlay cache.
    loader.cache.clearRetainingCapacity();
    const fallback = opt.input and requested == 5 and !std.ascii.startsWithIgnoreCase(bg.name, "balloonc");
    // A stacked question owns status unless only the editor has artwork.
    // In an input-only pack, the built-in question cannot animate the pack's
    // icons. Use the editor sidecar and avoid reopening the missing dialogue.
    if (mode == .editor and mode.editor.actor.editor.?.dialogue_end != 0 and
        (opt.online != null or opt.sender != null or opt.number != null))
    {
        const actor = mode.editor.actor;
        const body: u32 = @intCast(@max(0, actor.balloon));
        const skinned = fallback or try loader.firstRootName(try names.backgrounds(arena, actor.scope, body, false)) != null or
            (try names.inventory(&loader, actor.scope, body, actor.balloon_fallbacks)).selected != null;
        mode.editor.plain_question.* = !skinned;
        if (skinned) {
            opt.sender = null;
            opt.number = null;
            opt.online = null;
            opt.online_elapsed_ms = null;
        }
    }
    if (opt.input and !descriptor.boolean(fields.get("use_input_alpha"), false)) {
        for (dst.pixels) |*p| if (p.a != 0) {
            p.a = 255;
        };
    }
    var geo = try geometry.resolve(&fields, dst.width, dst.height, if (opt.input and !fallback) id else null);
    if (!opt.input and id >= 2) geo.side_heights = try Background.sideHeights(&loader, opt.scope);
    const disabled_used = opt.disabled or for (opt.spans) |*span| {
        if (span.link_palette != null) break true;
        if (span.style.color) |color| if (color == .disable) break true;
    } else false;
    var theme = try styles.resolveImage(&fields, dst, disabled_used);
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
        if (requested == 5) theme.box.height = theme.body.height;
        buttons = try parts.buttons(dst, &geo.box, requested, opt, if (mode == .editor) mode.editor.actor.editor.?.mode_switch else null);
        paint.fill(dst, geo.box, theme.box_background);
    }
    var local_fonts: FontFiles = .{};
    defer local_fonts.deinit();
    if (opt.input or !geo.vertical) {
        const body = !opt.input and (opt.text.len != 0 or opt.labels.len != 0);
        try local_fonts.loadBalloon(io, arena, dir, &.{
            if (body) theme.body.name else "",
            if (body and (opt.disabled or opt.spans.len > 0)) theme.disabled.name else "",
            if (opt.input and opt.text.len != 0) theme.box.name else "",
            if (opt.sender != null) theme.sender.name else "",
            if (opt.number != null) theme.number.name else "",
        });
        for ([_]*model.Font{ &theme.body, &theme.disabled, &theme.box, &theme.sender, &theme.number }) |font| {
            font.name = try local_fonts.families(arena, font.name);
            if (font.name.len == 0) font.name = (model.Font{}).name;
            if (local_fonts.len != 0) font.files = &local_fonts;
        }
    }
    var overlays = Overlays{ .outside = parts.outside };
    const alpha = if (opt.marker or opt.up or opt.down or opt.online != null or opt.sender != null or opt.wait or opt.text.len != 0 or opt.labels.len != 0)
        try overlays.silhouette(arena, dst)
    else
        &.{};
    const marker = if (opt.marker or opt.inline_markers) try parts.get(.marker, 0, opt.marker) else null;
    var body_options = opt;
    body_options.inline_marker = marker;
    body_options.marker_outside = parts.outside;
    const indent = if (opt.marker and marker != null) (if (geo.vertical) marker.?.height else marker.?.width) + 2 else 0;
    const page = try drawBody(arena, dst, geo, body_options, &theme, indent, if (mode == .editor) mode.editor.completion else "");
    if (opt.marker and page.first == 0) {
        var pos = geo.origin;
        if (geo.vertical) pos.x -= @intCast(marker.?.width);
        _ = overlays.add(marker.?, pos);
    }
    if (opt.up or page.first != 0) {
        if (try parts.get(.arrow_up, 0, opt.up)) |icon| buttons.arrows[0] = overlays.add(icon, geo.arrow[0]);
    }
    if (opt.down or page.first + page.visible < page.lines) {
        if (try parts.get(.arrow_down, 0, opt.down)) |icon| buttons.arrows[1] = overlays.add(icon, geo.arrow[1]);
    }
    if (opt.wait) {
        if (try parts.get(.wait, 0, !opt.optional_wait)) |icon| _ = overlays.add(icon, geo.wait);
    }
    var after: ?u32 = null;
    var indicator: [49]sm.Pixel = undefined;
    if (opt.online != null) {
        const icon = try parts.online(opt, &after) orelse blk: {
            @memset(&indicator, .{ .r = 0, .g = 148, .b = 94, .a = 255 });
            break :blk sm.Bitmap{ .width = 7, .height = 7, .pixels = &indicator };
        };
        _ = overlays.add(icon, geo.online);
    }
    if (opt.sender) |sender| {
        if (try parts.get(.sstp, 0, false)) |icon| _ = overlays.add(icon, geo.sstp);
        try caption(arena, dst, geo, theme.sender, sender, false);
    }
    if (opt.number) |number| try caption(arena, dst, geo, theme.number, number, true);
    const canvas = try overlays.finish(arena, dst, alpha);
    if (mode == .editor) {
        buttons.editor_arrows = buttons.arrows;
        buttons.arrows = .{ null, null };
    }
    return .{
        .canvas = canvas,
        .body_size = if (canvas.bitmap.width != dst.width or canvas.bitmap.height != dst.height) .{ .x = @intCast(dst.width), .y = @intCast(dst.height) } else null,
        .online_after_ms = after,
        .asset = bg.name,
        .scope = opt.scope,
        .id = id,
        .input = opt.input,
        .geometry = geo,
        .page = page,
        .buttons = buttons,
        .editor_height = if (mode == .editor) dst.height else 0,
        .editor_page = if (mode == .editor) .{ .first = page.first, .visible = page.visible, .lines = page.lines } else null,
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
    var body_options = opt;
    var marker_pixels: [36]sm.Pixel = undefined;
    if (opt.inline_markers) {
        @memset(&marker_pixels, .{ .r = ink.r, .g = ink.g, .b = ink.b, .a = 255 });
        body_options.inline_marker = .{ .width = 6, .height = 6, .pixels = &marker_pixels };
    }
    const page = try drawBody(arena, dst, geo, body_options, &theme, if (opt.marker) 12 else 0, "");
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
    const body = if (result.body_size) |size| sm.Bitmap{ .width = @intCast(size.x), .height = @intCast(size.y), .pixels = &.{} } else balloon;
    var point = try positioning.place(meta.descriptor, meta.surface, result.scope, body_id, character, body, result.geometry);
    point.x += result.canvas.x;
    point.y += result.canvas.y;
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

test "positioned full blocks advance like native text across odd heights and font switches" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var p = @import("player.zig").Player.init(std.testing.allocator, 0, null);
    defer p.deinit();
    const strip = "\\f[name,monospace]\\f[color,255,0,0]██\\f[name,Noto Sans CJK JP]██\\f[color,0,0,255]███";
    // A relative move ends the solid strip. Without it the trailing X
    // makes the second row ordinary text, shaped by the same native fonts.
    try p.start("\\_q\\f[height,13]\\_l[0,0]" ++ strip ++ "\\_l[@0,]X\\n\\_l[0,24]" ++ strip ++ "\\f[color,default]X", false, 0);
    try std.testing.expect((try p.step(0)).? == .finished);
    const actor = (try p.actors(a))[0];
    const result = plain(a, 0, .{ .text = actor.text, .spans = actor.spans }) catch |err| switch (@as(anyerror, err)) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    const runs = result.page.runs;
    try std.testing.expectEqual(8, runs.len);
    for (runs[0..4], runs[4..]) |solid, native| {
        try std.testing.expectEqual(native.bounds.left, solid.bounds.left);
        try std.testing.expectEqual(native.bounds.right, solid.bounds.right);
    }
    const last = runs[2].bounds;
    try std.testing.expectEqual(sm.Pixel{ .r = 0, .g = 0, .b = 255, .a = 255 }, result.canvas.bitmap.at(@intCast(last.right - 1), @intCast(last.top)).*);
}

test "positioned full blocks overlap in script order, clip instead of wrapping and leave leading unpainted" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var geo = try geometry.resolve(&.{}, 24, 32, null);
    geo.valid = .{ .left = 3, .top = 2, .right = 16, .bottom = 20 };
    geo.origin = .{ .x = 4, .y = 3 };
    geo.wrap = geo.origin.x;
    const dst = try sm.Bitmap.init(a, 24, 32);
    const clear = sm.Pixel{ .r = 0, .g = 0, .b = 0, .a = 0 };
    const red = sm.Pixel{ .r = 255, .g = 0, .b = 0, .a = 255 };
    const blue = sm.Pixel{ .r = 0, .g = 0, .b = 255, .a = 255 };
    @memset(dst.pixels, clear);
    // Cover the clip even with a narrow system fallback font.
    const row = "\u{fffc}████████████████";
    const n = row.len;
    const page = drawBody(a, dst, geo, .{
        .text = row ++ row ++ row,
        .spans = &.{
            .{ .start = 0, .end = 3, .layout = .{ .position = .{ .x = .{ .value = -2 }, .y = .{ .value = -2 } } } },
            .{ .start = n, .end = n + 3, .layout = .{ .position = .{ .x = .{ .value = 4 }, .y = .{} } } },
            .{ .start = n + 3, .end = 2 * n, .style = .{ .color = .{ .rgb = 0x0000ff }, .height = 12 } },
            .{ .start = 2 * n, .end = 2 * n + 3, .layout = .{ .position = .{ .x = .{ .value = 6 }, .y = .{ .value = 14 } } } },
        },
    }, &.{ .body = .{ .name = "Missing test face", .height = 8, .color = .{ .r = 255 } } }, 0, "") catch |err| switch (@as(anyerror, err)) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expectEqual(3, page.runs.len);
    try std.testing.expect(page.runs[1].bounds.right > geo.valid.right);
    for (0..dst.height) |y| {
        for (0..dst.width) |x| {
            const expected = if (x >= 8 and x < 16 and y >= 3 and y < 15)
                blue
            else if ((x >= 3 and x < 16 and y >= 2 and y < 9) or (x >= 10 and x < 16 and y >= 17 and y < 20))
                red
            else
                clear;
            try std.testing.expectEqual(expected, dst.at(@intCast(x), @intCast(y)).*);
        }
    }
}

test "positioned full blocks preserve late color spans beyond the ordinary dialogue and editor limits" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const cell = "\u{fffc}█";
    const count = 11000;
    const text = try a.alloc(u8, count * cell.len);
    const spans = try a.alloc(t.Span, count * 2);
    for (0..count) |i| {
        const off = i * cell.len;
        @memcpy(text[off..][0..cell.len], cell);
        spans[2 * i] = .{ .start = off, .end = off + 3, .layout = .{ .position = .{
            .x = .{ .value = @floatFromInt(2 * (i % 100)) },
            .y = .{ .value = @floatFromInt(i / 100) },
        } } };
        spans[2 * i + 1] = .{ .start = off + 3, .end = off + cell.len, .style = .{ .color = .{ .rgb = @intCast(i) } } };
    }
    try std.testing.expectError(error.TextTooLong, plain(a, 0, .{ .text = text }));
    try std.testing.expectError(error.TextTooLong, plain(a, 0, .{ .input = true, .text = text, .spans = spans }));
    const result = plain(a, 0, .{ .text = text, .spans = spans, .font_height = 8 }) catch |err| switch (@as(anyerror, err)) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expectEqual(110, result.page.lines);
    const origin = result.geometry.origin;
    try std.testing.expectEqual(sm.Pixel{ .r = 0, .g = 42, .b = 247, .a = 255 }, result.canvas.bitmap.at(@intCast(origin.x + 198), @intCast(origin.y + 109)).*);
}

test "positioned full blocks keep decorated links and surrounding prose on the native path" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const geo = try geometry.resolve(&.{}, 180, 80, null);
    const actual = try sm.Bitmap.init(a, 180, 80);
    const expected = try sm.Bitmap.init(a, 180, 80);
    const clear = sm.Pixel{ .r = 0, .g = 0, .b = 0, .a = 0 };
    @memset(actual.pixels, clear);
    @memset(expected.pixels, clear);
    const theme: model.Styles = .{ .selected = .{ .square = true, .brush = .{ .g = 200 } } };
    const labels = &[_]model.Label{.{ .text = "█" }};
    const page = drawBody(a, actual, geo, .{
        .text = "\u{fffc}█\u{fffc}█\u{fffc}A█B",
        .spans = &.{
            .{ .start = 0, .end = 3, .layout = .{ .position = .{ .x = .{ .value = 80 } } } },
            .{ .start = 6, .end = 9, .layout = .{ .position = .{ .x = .{} } } },
            .{ .start = 9, .end = 12, .label = 0 },
            .{ .start = 12, .end = 15, .layout = .{ .position = .{ .x = .{ .relative = true } } } },
        },
        .selected = 0,
        .labels = labels,
    }, &theme, 0, "") catch |err| switch (@as(anyerror, err)) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    const reference = try drawBody(a, expected, geo, .{
        .text = "█A█B",
        .spans = &.{.{ .start = 0, .end = 3, .label = 0 }},
        .selected = 0,
        .labels = labels,
    }, &theme, 0, "");
    try std.testing.expectEqual(0, page.runs[1].label);
    try std.testing.expectEqual(reference.runs[0].bounds, page.runs[1].bounds);
    try std.testing.expectEqual(reference.runs[1].bounds, page.runs[2].bounds);
    const x: u32 = @intCast(geo.origin.x + 80);
    try std.testing.expectEqual(255, actual.at(x, @intCast(geo.origin.y)).a);
    for (0..actual.height) |y| {
        const start = y * actual.width;
        try std.testing.expectEqualSlices(sm.Pixel, expected.pixels[start..][0..x], actual.pixels[start..][0..x]);
    }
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
