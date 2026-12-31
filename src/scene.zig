//! Each live Shell and Balloon is painted and hit-tested in its own bitmap coordinates.
const std = @import("std");
const t = @import("live_types.zig");
const shell = @import("surface.zig");
const sm = @import("surface/model.zig");
const desktopAlignment = @import("surface/defaults.zig").desktopAlignment;
const SurfaceBase = @import("surface/defaults.zig").SurfaceBase;
const image = @import("surface/image.zig");
const overlay = @import("surface/overlay.zig");
const collision = @import("surface/collision.zig");
const Engine = @import("gpu.zig").Engine;
const Axes = @import("desktop/scaling.zig").Axes;
const balloon = @import("balloon.zig");
const artwork = @import("balloon/inline.zig");
const positioning = @import("balloon/positioning.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Size = struct {
    scope: u32,
    width: u32,
    height: u32,
    scroll_page: u64 = 0,
    first: u32 = 0,
    lines: u32 = 0,
    visible: u32 = 0,
    editor_page: ?balloon.EditorPage = null,
    inline_editor: u64 = 0,
};

const Target = struct {
    bounds: balloon.model.Rect,
    label: u32,
    choice_revision: u64,

    fn collect(a: Allocator, result: *const balloon.Result, actor: *const t.Actor) ![]const Target {
        var targets: std.ArrayList(Target) = .empty;
        for (result.page.runs) |run| {
            const label = run.label orelse continue;
            const clip = result.page.runClip(run, actor.spans, result.geometry.valid);
            const cell = balloon.flow.labelCell(run, result.geometry.vertical);
            const bounds: balloon.model.Rect = .{
                .left = @max(clip.left, cell.left),
                .top = @max(clip.top, cell.top),
                .right = @min(clip.right, cell.right),
                .bottom = @min(clip.bottom, cell.bottom),
            };
            if (bounds.left < bounds.right and bounds.top < bounds.bottom)
                try targets.append(a, .{ .bounds = bounds, .label = label, .choice_revision = actor.links[label].revision });
        }
        return targets.items;
    }
};

// One entry per pair of frames. The Shell metadata owns the original signed
// canvas bounds; the Balloon's targets use its unscaled page coordinates.
const HitMap = struct {
    metadata: *const shell.Metadata = &.{},
    flip_x: bool = false,
    flip_y: bool = false,
    balloon_width: u32 = 0,
    balloon_height: u32 = 0,
    balloon_origin: t.Point = .{},
    targets: []const Target = &.{},
    buttons: balloon.Buttons = .{},
    editor_height: u32 = 0,
    editor_serial: u64 = 0,
    link_revision: u64 = 0,

    fn axis(value: i32, logical: u32, displayed: u32, origin: i32, flip: bool) i32 {
        const pixel: i64 = if (flip) @as(i64, displayed) - 1 - value else value;
        const coordinate = @divFloor(pixel * logical, displayed) + origin;
        return @intCast(std.math.clamp(coordinate, std.math.minInt(i32), std.math.maxInt(i32)));
    }

    fn local(self: *const HitMap, frame: *const t.Frame, p: t.Point) t.Point {
        const bitmap = frame.bitmap.?;
        const meta = self.metadata;
        return switch (frame.id.part) {
            .shell => .{
                .x = axis(p.x, meta.width, bitmap.width, meta.left, self.flip_x),
                .y = axis(p.y, meta.height, bitmap.height, meta.top, self.flip_y),
            },
            .balloon => .{
                .x = axis(p.x, self.balloon_width, bitmap.width, self.balloon_origin.x, false),
                .y = axis(p.y, self.balloon_height, bitmap.height, self.balloon_origin.y, false),
            },
        };
    }

    fn hit(self: *const HitMap, frame: *const t.Frame, p: t.Point, captured: bool) t.Hit {
        const bitmap = frame.input_bitmap orelse frame.bitmap.?;
        if (!captured and (p.x < 0 or p.y < 0 or p.x >= bitmap.width or p.y >= bitmap.height)) return .{};
        if (frame.select_epoch) |epoch| {
            const point = self.local(frame, p);
            const meta = self.metadata;
            const b = collision.canvasBounds(meta.left, meta.top, meta.width, meta.height);
            return .{
                .part = .shell,
                .scope = frame.id.scope,
                .point = point,
                .region = .{ .nodrag = true, .nocontextmenu = true },
                .selection = .{ .epoch = epoch, .endpoint = .{
                    .x = std.math.clamp(point.x, b.left, b.right),
                    .y = std.math.clamp(point.y, b.top, b.bottom),
                } },
            };
        }
        if (captured or bitmap.at(@intCast(p.x), @intCast(p.y)).a == 0) return .{};
        const point = self.local(frame, p);
        if (frame.id.part == .shell)
            return .{ .part = .shell, .scope = frame.id.scope, .point = point, .region = self.metadata.hit(point.x, point.y) };
        var result: t.Hit = .{ .part = .balloon, .scope = frame.id.scope, .point = point, .link_revision = self.link_revision };
        for (self.buttons.editor_arrows, 0..) |arrow, i| {
            const b = arrow orelse continue;
            if (point.x >= b.left and point.x < b.right and point.y >= b.top and point.y < b.bottom) {
                result.scroll_arrow = if (i == 0) .up else .down;
                result.editor_serial = self.editor_serial;
                return result;
            }
        }
        for (self.buttons.arrows, 0..) |arrow, i| {
            const b = arrow orelse continue;
            if (point.x >= b.left and point.x < b.right and point.y >= b.top and point.y < b.bottom) {
                result.scroll_arrow = if (i == 0) .up else .down;
                return result;
            }
        }
        if (self.editor_height != 0 and point.y < self.editor_height) {
            result.editor = .field;
            result.editor_serial = self.editor_serial;
            if (self.buttons.slider) |track| {
                const b = track.bounds;
                if (point.x >= b.left and point.x < b.right and point.y >= b.top and point.y < b.bottom) result.editor = .slider;
            }
            inline for (.{ "ok", "cancel", "mode" }) |name| {
                if (@field(self.buttons, name)) |b| {
                    if (point.x >= b.left and point.x < b.right and point.y >= b.top and point.y < b.bottom)
                        result.editor = @field(@TypeOf(result.editor), name);
                }
            }
            return result;
        }
        for (self.targets) |target| {
            const b = target.bounds;
            if (point.x >= b.left and point.x < b.right and point.y >= b.top and point.y < b.bottom) {
                result.label = target.label;
                result.choice_revision = target.choice_revision;
            }
        }
        return result;
    }
};

/// Borrows the frame arena and the renderer until the next draw.
pub const View = struct {
    frames: []t.Frame,
    // Player slot bits, independent of the sorted native frame order.
    speech_slots: t.ScopeMask = 0,
    balloon_extents: [t.max_scopes]u32 = @splat(0),
    next_online: ?u64 = null,
    sizes: []const Size,
    hits: []const HitMap,

    fn visibleIndex(self: *const View, id: t.WindowId) ?usize {
        const part: usize = @intFromBool(id.part == .balloon);
        for (0..self.hits.len) |i| {
            const index = 2 * i + part;
            const frame = &self.frames[index];
            if (frame.id.scope == id.scope) return if (frame.bitmap != null) index else null;
        }
        return null;
    }

    /// Captured gestures can continue over transparent pixels and outside the window.
    pub fn local(self: *const View, id: t.WindowId, p: t.Point) ?t.Point {
        const i = self.visibleIndex(id) orelse return null;
        return self.hits[i / 2].local(&self.frames[i], p);
    }

    pub fn hit(self: *const View, id: t.WindowId, p: t.Point) t.Hit {
        const i = self.visibleIndex(id) orelse return .{};
        return self.hits[i / 2].hit(&self.frames[i], p, false);
    }

    pub fn sliderSample(self: *const View, id: t.WindowId, p: t.Point, grab: ?i32) ?struct { hit: t.Hit, offset: i32 } {
        const i = self.visibleIndex(id) orelse return null;
        const map = &self.hits[i / 2];
        const track = map.buttons.slider orelse return null;
        const point = map.local(&self.frames[i], p);
        const offset = grab orelse track.grabOffset(point.x);
        return .{ .offset = offset, .hit = .{
            .part = .balloon,
            .scope = id.scope,
            .point = point,
            .editor = .slider,
            .editor_serial = map.editor_serial,
            .slider_value = track.valueAt(point.x -| offset),
        } };
    }

    pub fn capturedSelection(self: *const View, id: t.WindowId, p: t.Point) t.Hit {
        const i = self.visibleIndex(id) orelse return .{};
        return self.hits[i / 2].hit(&self.frames[i], p, true);
    }
};

const max_display_scale = 400;

// surface/image limits either resampled dimension to 4096 pixels. Keep a
// larger native image at 100% rather than shrinking it on a zoom-in.
pub fn displayScale(bitmap: sm.Bitmap, requested: u32) u32 {
    const extent = @max(bitmap.width, bitmap.height);
    if (requested >= 100 and extent >= 4096) return 100;
    return @min(requested, 4096 * 100 / extent);
}

fn fit(bitmap: sm.Bitmap, scale: Axes) Axes {
    // Preserve native-size behavior for large art at uniform display zoom.
    if (scale.x == scale.y and scale.x > 0 and @mod(scale.x, 100) == 0)
        return Axes.uniform(displayScale(bitmap, @intCast(@divExact(scale.x, 100))));
    // Limit both axes together so a very large request keeps its aspect.
    const extent = @max(@as(i64, bitmap.width) * @abs(scale.x), @as(i64, bitmap.height) * @abs(scale.y));
    const limit = 4096 * 10000;
    if (extent <= limit) return scale;
    return .{ .x = fitAxis(scale.x, extent), .y = fitAxis(scale.y, extent) };
}

fn fitAxis(value: i32, extent: i64) i32 {
    const result = @divTrunc(@as(i64, value) * 4096 * 10000, extent);
    return if (result != 0) @intCast(result) else std.math.sign(value);
}

fn transform(engine: *Engine, gpa: Allocator, a: Allocator, bitmap: sm.Bitmap, scale: Axes, alpha: u8) !sm.Bitmap {
    if (std.meta.eql(scale, Axes{}) and alpha == 255) return bitmap;
    var buf: [2][16]u8 = undefined;
    const element = image.displayElement(&buf, scale, alpha);
    // The GPU resampler doesn't reflect source coordinates.
    if (engine.mode != .cpu and element.scale != null and scale.x > 0 and scale.y > 0) {
        const size = try image.dimensions(bitmap, element);
        if (engine.wantsScale(bitmap, size)) {
            const output = try sm.Bitmap.init(a, size.width, size.height);
            if (engine.scale(gpa, bitmap, output, alpha)) return output;
            a.free(output.pixels);
        }
    }
    return image.transform(a, bitmap, element);
}

fn scaled(value: i32, percent: u32) !i32 {
    return std.math.cast(i32, @divTrunc(@as(i64, value) * percent, 100)) orelse error.InvalidImageSize;
}

fn baseAxis(value: ?i32, scale: i32, origin: i32, extent: u32, fallback: u32) i32 {
    const logical = value orelse return @intCast(fallback);
    const offset = @divTrunc(@as(i64, logical) * @abs(scale), 10000) - origin;
    const displayed = if (scale < 0) @as(i64, extent) - offset else offset;
    return std.math.cast(i32, displayed) orelse @intCast(fallback);
}

// Scaling a window leaves its base point fixed in desktop coordinates.
// Keep this translation out of the bitmap's logical collision coordinates.
fn pivotShift(base: ?i32, extent: u32, normal: i32, actual: i32, center: bool) i32 {
    if (normal == actual) return 0;
    const anchor: i64 = base orelse @as(i32, @intCast(if (center) extent / 2 else extent));
    const reflected = @as(i64, extent) - anchor;
    const before = (if (normal < 0) reflected else anchor) * @abs(normal);
    const after = (if (actual < 0) reflected else anchor) * @abs(actual);
    const delta = @divTrunc(before - after, 10000);
    if (@abs(delta) > positioning.coordinate_limit) return 0;
    return @intCast(delta);
}

// A retained picture owns its pixels and hit map independently of the
// current revision. Only the descriptor is shared with other pictures.
const Picture = struct {
    pool: std.heap.ArenaAllocator,
    text: *ShellText,
    metadata: *shell.Metadata,
    canvas: sm.Canvas,
    shell_alignment: ?t.DesktopAlignment,
    shell_base: ?struct { revision: ?u64, value: SurfaceBase } = null,
    variant: ?struct { scale: Axes, alpha: u8, bitmap: sm.Bitmap, id: u64 } = null,
    annotation: ?struct { options: overlay.Options, bitmap: sm.Bitmap, id: u64 } = null,

    fn load(cache: *ShellCache, gpa: Allocator, scene: t.Scene, id: u32, selection: sm.Selection) !Picture {
        var pool = std.heap.ArenaAllocator.init(gpa);
        errdefer pool.deinit();
        const a = pool.allocator();
        const metadata = try a.create(shell.Metadata);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const text = cache.text.?;
        const canvas = try cache.resources.?.render(scratch.allocator(), &cache.definitions, text.text, id, selection, .{
            .alpha = scene.alpha,
            .paint_black = scene.paint_black,
            .no_move = scene.no_move,
            .metadata = metadata,
            .logical = true,
            .output = a,
        });
        // A move changes the origin without growing the bitmap. The cached
        // picture must still leave room for a balloon at any later zoom.
        const ignored = selection.render_policy.ignore_seriko_move;
        const pending: sm.Offset = if (ignored) metadata.layout.movement else .{};
        const farthest = @max(@abs(@as(i64, canvas.x) + pending.x), @abs(@as(i64, canvas.y) + pending.y));
        const max_origin = positioning.coordinate_limit - sm.Bitmap.max_dimension;
        if (farthest * displayScale(canvas.bitmap, max_display_scale) / 100 > max_origin) {
            if (!ignored) return error.InvalidMoveOrigin;
            // Keep the unshifted pixels, but never restore an unsafe origin.
            metadata.layout.movement = .{};
        }
        text.refs += 1;
        return .{
            .pool = pool,
            .text = text,
            .metadata = metadata,
            .canvas = canvas,
            .shell_alignment = desktopAlignment(metadata.descriptor, selection.scope, .shell),
        };
    }

    fn referenceBase(self: *Picture, descriptor: t.Bytes, revision: ?u64, ghost: t.Bytes) SurfaceBase {
        if (self.shell_base == null or self.shell_base.?.revision != revision) {
            var base = SurfaceBase.resolve("", descriptor, self.metadata.scope);
            if (self.metadata.surface) |surface| {
                if (surface.base_x) |x| base.x = x;
                if (surface.base_y) |y| base.y = y;
            }
            self.shell_base = .{ .revision = revision, .value = base };
        }
        // A Ghost-only reload does not advance the Shell revision.
        var base = self.shell_base.?.value;
        if (ghost.len != 0 and (base.x == null or base.y == null)) {
            const fallback = SurfaceBase.resolve(ghost, "", self.metadata.scope);
            base.x = base.x orelse fallback.x;
            base.y = base.y orelse fallback.y;
        }
        return base;
    }

    // SERIKO move is the compositor's final translation. A retained frame
    // needs only its geometry recomposed, never new pixels or file access.
    fn position(meta: *shell.Metadata, ignore: bool) bool {
        const move: sm.Offset = if (ignore) .{} else meta.layout.movement;
        if (meta.layout.x == move.x and meta.layout.y == move.y) return false;
        meta.left = meta.left - meta.layout.x + move.x;
        meta.top = meta.top - meta.layout.y + move.y;
        meta.layout.x = move.x;
        meta.layout.y = move.y;
        return true;
    }

    fn applyMovement(self: *Picture, gpa: Allocator, ignore: bool) void {
        const meta = self.metadata;
        if (!position(meta, ignore)) return;
        self.canvas.x = meta.left;
        self.canvas.y = meta.top;
        self.clearAnnotation(gpa);
    }

    fn clearAnnotation(self: *Picture, gpa: Allocator) void {
        if (self.annotation) |old| gpa.free(old.bitmap.pixels);
        self.annotation = null;
    }

    fn annotate(self: *Picture, gpa: Allocator, renderer: *Renderer, frame: *t.Frame, options: overlay.Options) !void {
        if (!options.selecting and options.mode == .off) {
            self.clearAnnotation(gpa);
            return;
        }
        if (self.annotation == null or !std.meta.eql(self.annotation.?.options, options)) {
            const src = frame.bitmap.?;
            const dst = if (self.annotation) |old| old.bitmap else try sm.Bitmap.init(gpa, src.width, src.height);
            self.annotation = null;
            errdefer gpa.free(dst.pixels);
            try overlay.draw(gpa, dst, src, self.metadata, options);
            renderer.bitmap_id += 1;
            self.annotation = .{ .options = options, .bitmap = dst, .id = renderer.bitmap_id };
        }
        if (!options.selecting) frame.input_bitmap = frame.bitmap;
        frame.bitmap = self.annotation.?.bitmap;
        frame.bitmap_id = self.annotation.?.id;
    }

    fn releaseVariant(self: *Picture, gpa: Allocator) void {
        self.clearAnnotation(gpa);
        if (self.variant) |v| {
            if (v.bitmap.pixels.ptr != self.canvas.bitmap.pixels.ptr) gpa.free(v.bitmap.pixels);
            self.variant = null;
        }
    }

    fn deinit(self: *Picture, gpa: Allocator) void {
        self.releaseVariant(gpa);
        self.text.release(gpa);
        self.pool.deinit();
    }

    fn display(self: *Picture, gpa: Allocator, renderer: *Renderer, requested: Axes, alpha: u8) !sm.Canvas {
        const scale = fit(self.canvas.bitmap, requested);
        if (self.variant == null or !std.meta.eql(self.variant.?.scale, scale) or self.variant.?.alpha != alpha) {
            self.releaseVariant(gpa);
            // Do not initialize the optional's payload until its pixels exist.
            const bitmap = try transform(&renderer.engine, gpa, gpa, self.canvas.bitmap, scale, alpha);
            renderer.bitmap_id += 1;
            self.variant = .{ .scale = scale, .alpha = alpha, .bitmap = bitmap, .id = renderer.bitmap_id };
        }
        return .{
            .bitmap = self.variant.?.bitmap,
            .x = std.math.cast(i32, @divTrunc(@as(i64, self.canvas.x) * @abs(scale.x), 10000)) orelse return error.InvalidImageSize,
            .y = std.math.cast(i32, @divTrunc(@as(i64, self.canvas.y) * @abs(scale.y), 10000)) orelse return error.InvalidImageSize,
        };
    }
};

// Cache the request separately from the last usable picture: a missing
// surface (including an absent partner) mustn't cause a reload per glyph.
const Request = struct {
    pool: std.heap.ArenaAllocator,
    path: t.Bytes,
    alpha: sm.Alpha,
    paint_black: ?bool,
    no_move: bool,
    id: u32,
    selection: sm.Selection,
    shell_revision: u64,
    rejected_move: bool = false,

    fn init(gpa: Allocator, scene: t.Scene, actor: *const t.Actor) !Request {
        var pool = std.heap.ArenaAllocator.init(gpa);
        errdefer pool.deinit();
        const a = pool.allocator();
        const path = try a.dupe(u8, scene.shell);
        const selection: sm.Selection = .{
            // Wardrobe and Motion already supplied the live state.
            .defaults = false,
            .render_policy = scene.render_policy,
            .scope = actor.scope,
            .binds = try a.dupe(u32, actor.binds),
            .unbinds = try a.dupe(u32, actor.unbinds),
            .frames = try a.dupe(sm.Frame, actor.frames),
        };
        return .{
            .pool = pool,
            .path = path,
            .shell_revision = scene.shell_revision,
            .alpha = shell.alphaMode(scene.alpha orelse "0"),
            .paint_black = scene.paint_black,
            .no_move = scene.no_move,
            .id = @intCast(actor.surface),
            .selection = selection,
        };
    }

    fn matches(self: *const Request, scene: t.Scene, actor: *const t.Actor) bool {
        const s = self.selection;
        if (self.rejected_move and scene.render_policy.ignore_seriko_move) return false;
        if (self.shell_revision != scene.shell_revision or s.render_policy.defined_only != scene.render_policy.defined_only or
            self.id != actor.surface or self.alpha != shell.alphaMode(scene.alpha orelse "0") or
            self.paint_black != scene.paint_black or self.no_move != scene.no_move or
            !std.mem.eql(u32, s.binds, actor.binds) or !std.mem.eql(u32, s.unbinds, actor.unbinds) or
            s.frames.len != actor.frames.len) return false;
        for (s.frames, actor.frames) |old, new| if (!std.meta.eql(old, new)) return false;
        return true;
    }

    fn resolve(cache: *ShellCache, io: Io, gpa: Allocator, scene: t.Scene, requested: u32, layers: sm.Selection, retain: bool, rejected_move: ?*bool) !?Picture {
        return resolvePose(cache, io, gpa, scene, requested, layers, retain, rejected_move) catch |err| switch (err) {
            error.FileNotFound => null,
            error.InvalidPng, error.InvalidImageSize, error.UnsupportedAnimatedPng, error.ImageBudgetExceeded, error.EndOfStream, error.FileTooBig, error.AccessDenied, error.PermissionDenied, error.UnexpectedEndOfFile, error.UnsafeShellPath, error.TooManyShellFiles => if (retain) null else return err,
            else => return err,
        };
    }

    fn resolvePose(cache: *ShellCache, io: Io, gpa: Allocator, scene: t.Scene, requested: u32, layers: sm.Selection, retain: bool, rejected_move: ?*bool) !?Picture {
        try cache.ensure(io, gpa, scene);
        var selection = layers;
        var id = requested;
        var unshifted: ?[]sm.Frame = null;
        defer if (unshifted) |frames| gpa.free(frames);
        while (true) {
            return Picture.load(cache, gpa, scene, id, selection) catch |err| switch (err) {
                error.InvalidImageSize, error.RenderLimitExceeded, error.InvalidMoveOrigin => {
                    if (err == error.InvalidMoveOrigin) {
                        if (rejected_move) |flag| flag.* = true;
                    }
                    // Only the compositor knows the total extent of nested
                    // parts. Preserve the last good picture; on first paint
                    // try the same selection once without script offsets.
                    for (selection.frames) |frame| {
                        if (frame.offset.x != 0 or frame.offset.y != 0) break;
                    } else {
                        // Even an unadjusted move pattern can be out of range.
                        if (err != error.InvalidMoveOrigin or selection.frames.len == 0) return err;
                        if (retain) return null;
                        selection.frames = &.{};
                        continue;
                    }
                    if (retain) return null;
                    const frames = try gpa.dupe(sm.Frame, selection.frames);
                    unshifted = frames;
                    for (frames) |*frame| frame.offset = .{};
                    selection.frames = frames;
                    continue;
                },
                error.AnimationNotFound, error.PatternNotFound => {
                    if (selection.frames.len == 0) return err;
                    selection.frames = &.{};
                    continue;
                },
                error.SurfaceNotFound, error.FileNotFound => {
                    // A pose may already be defined while its PNG or an
                    // element was missing from the original directory scan.
                    if (try cache.refreshOnMiss(io, gpa, scene)) continue;
                    if (retain or selection.scope > 1) return null;
                    const fallback: u32 = if (selection.scope == 0) 0 else 10;
                    if (id == fallback) return null;
                    id = fallback;
                    selection.frames = &.{};
                    continue;
                },
                else => return err,
            };
        }
    }
};

// Only the render thread knows which frame actually reached the display:
// the snapshot queue can coalesce any number of intermediate poses/pages.
const Speech = struct {
    frame: t.Frame,
    canvas_origin: t.Point = .{},
    width: u32,
    height: u32,
    targets: []const Target,
    link_revision: u64,
    buttons: balloon.Buttons,
    editor_height: u32,
    editor_serial: u64,
    lines: u32,
    editor_page: ?balloon.EditorPage = null,
    visible: u32,
};

const Slot = struct {
    request: ?Request = null,
    picture: ?Picture = null,
    shown: bool = false,
    scale: Axes = .{},
    alpha: u8 = 255,
    speech: ?Speech = null,
    online_since: ?u64 = null,
    scroll_page: u64 = 0,
    first: u32 = 0,
    seen: bool = false,
    hold_until: u64 = 0,
    displayed_base: ?t.Point = null,
    pivot_shift: t.Point = .{},

    fn visible(self: *const Slot) bool {
        return self.shown and self.picture != null and self.scale.x != 0 and self.scale.y != 0;
    }

    fn deinit(self: *Slot, gpa: Allocator) void {
        if (self.request) |*key| key.pool.deinit();
        if (self.picture) |*picture| picture.deinit(gpa);
    }

    // A missing request retains the last legal picture. Check the resolved
    // pose, not the requested ID: even the 0/10 fallback may be a raw image.
    fn canRetain(self: *const Slot, key: *const Request, scene: t.Scene) bool {
        if (!std.mem.eql(u8, key.path, scene.shell)) return false;
        const meta = if (self.picture) |*picture| picture.metadata else return true;
        return !scene.render_policy.defined_only or meta.surface.?.defined;
    }

    fn update(self: *Slot, cache: *ShellCache, io: Io, gpa: Allocator, scene: t.Scene, actor: *const t.Actor) !void {
        if (scene.shell_locked or scene.selection_epoch < self.hold_until) return;
        self.shown = actor.surface >= 0;
        self.scale = actor.scaling.effective(std.math.clamp(scene.shell_scale, 25, max_display_scale));
        // Take the factor from the picture that actually survived resolution,
        // including retained poses and policy changes without a new bitmap.
        defer if (!scene.render_policy.ignore_seriko_move) {
            if (self.picture) |*picture| self.scale = picture.metadata.window_scale.apply(self.scale);
        };
        self.alpha = actor.alpha;
        if (self.request) |*key| {
            if (!self.canRetain(key, scene)) {
                self.deinit(gpa);
                self.request = null;
                self.picture = null;
            } else {
                if (self.picture) |*retained| retained.applyMovement(gpa, scene.render_policy.ignore_seriko_move);
                if (key.matches(scene, actor)) return;
            }
        }
        if (actor.surface < 0) return;
        var next = try Request.init(gpa, scene, actor);
        errdefer next.pool.deinit();
        // Keep a same-Shell picture and hit map together until the replacement
        // has decoded. Remember a broken request too: retry on a new revision
        // or pose, not once per glyph. Launch and cross-Shell errors propagate.
        if (try Request.resolve(cache, io, gpa, scene, next.id, next.selection, self.picture != null, &next.rejected_move)) |picture| {
            if (self.picture) |*old| old.deinit(gpa);
            self.picture = picture;
        }
        if (self.request) |*key| key.pool.deinit();
        self.request = next;
    }
};

/// A same-script enter/leave cannot wait for a UI tick. Borrow the renderer
/// only under this gate, and return geometry by value before releasing it.
/// This lock is independent of the interpreter's input and snapshot queues.
pub const SelectionSource = struct {
    mutex: Io.Mutex = .init,
    current: ?*Renderer = null,

    // Protect the frame from an older snapshot already taken by the UI.
    // Once the new epoch arrives the mode in the snapshot owns the hold,
    // or has already ended (enter and leave can share a single tick).
    pub fn pin(self: *SelectionSource, io: Io, scope: u32, epoch: u64) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const renderer = self.current orelse return false;
        const slot = renderer.slots.getPtr(scope) orelse return false;
        if (!slot.visible()) return false;
        slot.hold_until = epoch;
        return true;
    }

    pub fn draw(self: *SelectionSource, renderer: *Renderer, io: Io, gpa: Allocator, a: Allocator, scene: t.Scene) !View {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.current = null;
        const view = try renderer.draw(io, gpa, a, scene);
        self.current = renderer;
        return view;
    }

    pub fn detach(self: *SelectionSource, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.current = null;
    }

    const Query = union(enum) {
        box: sm.Clip,
        name: t.Bytes,

        fn area(self: Query, meta: *const shell.Metadata) ?sm.Clip {
            const clip = collision.canvasBounds(meta.left, meta.top, meta.width, meta.height);
            return switch (self) {
                .box => |b| collision.intersect(b, clip),
                .name => |name| collision.namedBounds(&meta.layout, clip, name),
            };
        }
    };

    const Retained = struct { exact: bool, area: ?sm.Clip };

    fn retained(self: *SelectionSource, io: Io, scene: t.Scene, id: u32, layers: sm.Selection, query: Query) ?Retained {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const renderer = self.current orelse return null;
        const slot = renderer.slots.getPtr(layers.scope) orelse return null;
        if (scene.shell_locked) {
            if (!slot.visible()) return null;
            return .{ .exact = true, .area = query.area(slot.picture.?.metadata) };
        }
        const key = if (slot.request) |*r| r else return null;
        if (!slot.canRetain(key, scene)) return null;
        const picture = if (slot.picture) |*p| p else return null;
        // Do not mutate the display when a script asks for selection
        // geometry before the next UI tick.
        var meta = picture.metadata.*;
        _ = Picture.position(&meta, scene.render_policy.ignore_seriko_move);
        return .{
            .exact = key.matches(scene, &.{
                .surface = @intCast(id),
                .scope = layers.scope,
                .binds = layers.binds,
                .unbinds = layers.unbinds,
                .frames = layers.frames,
            }),
            .area = query.area(&meta),
        };
    }

    pub fn initial(self: *SelectionSource, io: Io, gpa: Allocator, scene: t.Scene, id: u32, layers: sm.Selection, query: Query) !?sm.Clip {
        const old = self.retained(io, scene, id, layers, query);
        if (old) |prior| if (prior.exact) return prior.area;
        if (scene.shell_locked) return null;
        // Match Slot.update: retry without missing frames, retain the last
        // usable picture, or resolve the primary/partner startup fallback.
        // The renderer is no longer locked. Do not mutate its source cache
        // from the interpreter thread, even for a same-Shell request.
        var cache: ShellCache = .{};
        defer cache.clear(gpa);
        var picture = try Request.resolve(&cache, io, gpa, scene, id, layers, old != null, null) orelse
            return if (old) |prior| prior.area else null;
        defer picture.deinit(gpa);
        return query.area(picture.metadata);
    }
};

const SpeechOptions = struct {
    facing: ?balloon.Facing = null,
    online_elapsed_ms: u64 = 0,
    scroll: u32 = std.math.maxInt(u32),
    pictures: []const ?sm.Bitmap = &.{},
};

fn renderSpeech(io: Io, a: Allocator, scene: *const t.Scene, actor: *const t.Actor, opt: SpeechOptions) !balloon.Result {
    const editor = actor.editor orelse return renderDialogue(io, a, scene, actor, opt);
    var plain_question = false;
    const box: ?balloon.Result = if (scene.balloon.len == 0) null else balloon.renderEditor(io, a, scene.balloon, actor, opt.facing, opt.online_elapsed_ms, &plain_question) catch |err| switch (err) {
        error.BalloonNotFound => null,
        else => return err,
    };
    const has_dialogue = box == null or editor.dialogue_end != 0;
    if (editor.slider == null) {
        if (box == null) {
            var draft = opt;
            draft.scroll = editor.scroll;
            return renderDialogue(io, a, scene, actor, draft);
        }
        if (!has_dialogue) return box.?;
    }

    // Keep the question and its live links below the editor. The slider
    // stays fixed even when the question or fallback text scrolls.
    var question = actor.*;
    if (box != null) question.text = actor.text[0..editor.dialogue_end];
    if (plain_question) {
        question.online = false;
        question.balloon_sender = null;
        question.balloon_number = null;
    }
    const plain: t.Scene = .{ .actors = &.{}, .shell = "", .master = scene.master, .balloon = "" };
    var result = if (has_dialogue) try renderDialogue(io, a, if (plain_question) &plain else scene, &question, opt) else box.?;
    const top = if (box) |b| b.canvas.bitmap.height else 0;
    const bottom = if (has_dialogue) result.canvas.bitmap.height else 0;
    const slider_height: u32 = if (editor.slider != null) balloon.slider.height else 0;
    const slider_width: u32 = if (editor.slider != null) balloon.slider.min_width else 0;
    const height = top + slider_height;
    const width = @max(result.canvas.bitmap.width, if (box) |b| b.canvas.bitmap.width else 0, slider_width);
    const canvas = try sm.Bitmap.init(a, width, height + bottom);
    // Compare the same undecorated bounds as the opposite side's PNG probe.
    // Keep the expanded row heights and canvas-relative hits for painting.
    var body_width: u32 = if (result.body_size) |size| @intCast(size.x) else result.canvas.bitmap.width;
    var body_height: u32 = if (result.body_size) |size| @intCast(size.y) else result.canvas.bitmap.height;
    if (box) |b| {
        copyRows(canvas, 0, b.canvas.bitmap);
        const dialogue_arrows = result.buttons.arrows;
        result.buttons = b.buttons;
        result.editor_page = b.editor_page;
        // DPI and animated status belong to the pack, even if the question
        // uses built-in art. Only one half can own the online marker.
        result.geometry.dpi = b.geometry.dpi;
        result.online_after_ms = b.online_after_ms orelse result.online_after_ms;
        if (has_dialogue) {
            const editor_width: u32 = if (b.body_size) |size| @intCast(size.x) else b.canvas.bitmap.width;
            const editor_height: u32 = if (b.body_size) |size| @intCast(size.y) else top;
            body_width = @max(body_width, editor_width);
            body_height += editor_height;
            if (result.alternate) |*other| {
                // A textarea without its own artwork also flips with the question.
                other.width = @max(other.width, if (b.alternate) |alt| alt.width else editor_width);
                other.height += if (b.alternate) |alt| alt.height else editor_height;
            }
        }
        // Once stacked, the origin is the canvas corner, not the editor's
        // original bitmap. Rebase every editor hit, including outlying arrows.
        inline for (.{ "ok", "cancel", "mode" }) |key| {
            if (@field(result.buttons, key)) |*rect| translateRect(rect, -b.canvas.x, -b.canvas.y);
        }
        for (&result.buttons.editor_arrows) |*arrow| if (arrow.*) |*rect| translateRect(rect, -b.canvas.x, -b.canvas.y);
        if (has_dialogue) result.buttons.arrows = dialogue_arrows;
    }
    if (editor.slider) |slider| balloon.slider.draw(canvas, @intCast(top), slider, &result.buttons);
    if (has_dialogue) {
        copyRows(canvas, height, result.canvas.bitmap);
        // The editor uses the composite window's coordinates. Shift the
        // question's logical hits once, including protruding decorations.
        const shift = @as(i32, @intCast(height)) - result.canvas.y;
        const dx = -result.canvas.x;
        for (result.page.runs) |*run| translateRect(&run.bounds, dx, shift);
        translateRect(&result.geometry.valid, dx, shift);
        if (result.page.choice_clip) |*clip| translateRect(clip, dx, shift);
        for (&result.buttons.arrows) |*arrow| if (arrow.*) |*rect| translateRect(rect, dx, shift);
    }
    result.canvas = .{ .bitmap = canvas };
    body_width = @max(body_width, slider_width);
    body_height += slider_height;
    result.body_size = if (body_width != width or body_height != canvas.height)
        .{ .x = @intCast(body_width), .y = @intCast(body_height) }
    else
        null;
    result.editor_height = height;
    // A stacked editor is a composite, not a replacement dialogue image.
    result.geometry.side_heights = .{ null, null };
    if (result.alternate) |*other| {
        other.width = @max(other.width, slider_width);
        other.height += slider_height;
    }
    return result;
}

fn translateRect(rect: *balloon.model.Rect, dx: i32, dy: i32) void {
    rect.left += dx;
    rect.right += dx;
    rect.top += dy;
    rect.bottom += dy;
}

fn copyRows(canvas: sm.Bitmap, start: u32, src: sm.Bitmap) void {
    for (0..src.height) |row| {
        const dest = canvas.pixels[(start + row) * canvas.width ..][0..canvas.width];
        @memcpy(dest[0..src.width], src.pixels[row * src.width ..][0..src.width]);
        @memset(dest[src.width..], .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    }
}

fn renderDialogue(io: Io, a: Allocator, scene: *const t.Scene, actor: *const t.Actor, opt: SpeechOptions) !balloon.Result {
    const path = scene.balloon;
    const labels = try a.alloc(balloon.model.Label, actor.links.len);
    for (labels, actor.links) |*label, link| {
        label.* = .{ .text = link.label, .kind = if (link.visited) .visited else if (link.anchor) .anchor else .choice };
    }
    var files: @import("balloon/font_files.zig") = .{};
    defer files.deinit();
    try files.load(io, a, scene.master, path, actor.spans);
    const options: balloon.Options = .{
        .font_files = if (files.len != 0) &files else null,
        .scope = actor.scope,
        .text = actor.text,
        .spans = actor.spans,
        .pictures = opt.pictures,
        .labels = labels,
        .selected = actor.selected,
        .scroll = opt.scroll,
        .inline_markers = actor.marker,
        .sender = actor.balloon_sender,
        .number = actor.balloon_number,
        .online = if (actor.online) 0 else null,
        .online_elapsed_ms = if (actor.online) opt.online_elapsed_ms else null,
        .optional_online = true,
        .wait = actor.wait,
        .optional_wait = true,
    };
    const id: u32 = @intCast(actor.balloon);
    if (path.len == 0) return try balloon.plain(a, id, options);
    return balloon.renderFacing(io, a, path, id, actor.balloon_fallbacks, options, opt.facing) catch |err| switch (err) {
        // An invisible editor would still capture keystrokes.
        error.BalloonNotFound => if (actor.editor != null) balloon.plain(a, id, options) else err,
        else => err,
    };
}

fn balloonOrigin(character: t.Point, point: balloon.model.Point) !t.Point {
    return .{
        .x = std.math.add(i32, character.x, point.x) catch return error.InvalidBalloonOffset,
        .y = std.math.add(i32, character.y, point.y) catch return error.InvalidBalloonOffset,
    };
}

fn placementGeometry(source: balloon.model.Geometry, offset: balloon.model.Point, percent: u32) !balloon.model.Geometry {
    var geo = source;
    geo.offset = .{ .x = try scaled(offset.x, percent), .y = try scaled(offset.y, percent) };
    for (&geo.side_heights) |*height| {
        if (height.*) |h| height.* = @intCast(@max(1, try scaled(@intCast(h), percent)));
    }
    return geo;
}

fn alternatePlacement(options: *positioning.LiveOptions, b: *const balloon.Result, scale: u32) !void {
    const other = b.alternate orelse return;
    var bitmap: sm.Bitmap = .{ .width = other.width, .height = other.height, .pixels = &.{} };
    const percent = displayScale(bitmap, scale);
    if (percent != 100) {
        var buf: [2][16]u8 = undefined;
        const size = try image.dimensions(bitmap, image.displayElement(&buf, Axes.uniform(percent), 255));
        bitmap.width = size.width;
        bitmap.height = size.height;
    }
    options.alternate = .{ .bitmap = bitmap, .geometry = try placementGeometry(b.geometry, other.offset, percent) };
}

// A speaking scope may never have had a picture. Keep only the decoded
// descriptor, not the Loader's directory scan or the redraw arena.
const ShellText = struct {
    refs: usize = 1,
    path: t.Bytes,
    revision: u64,
    text: t.Bytes,

    fn read(io: Io, a: Allocator, path: t.Bytes) !t.Bytes {
        if (path.len == 0) return "";
        var loader = shell.Loader.open(io, a, path) catch |err| switch (err) {
            error.FileNotFound => return "",
            else => return err,
        };
        defer loader.close();
        return try loader.textFile("descript.txt") orelse "";
    }

    fn load(io: Io, gpa: Allocator, scene: t.Scene) !*ShellText {
        var pool = std.heap.ArenaAllocator.init(gpa);
        defer pool.deinit();
        const text = try read(io, pool.allocator(), scene.shell);
        const path = try gpa.dupe(u8, scene.shell);
        errdefer gpa.free(path);
        const self = try gpa.create(ShellText);
        errdefer gpa.destroy(self);
        self.* = .{ .path = path, .revision = scene.shell_descriptor_revision orelse scene.shell_revision, .text = try gpa.dupe(u8, text) };
        return self;
    }

    fn release(self: *ShellText, gpa: Allocator) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        gpa.free(self.path);
        gpa.free(self.text);
        gpa.destroy(self);
    }
};

const ShellCache = struct {
    revision: u64 = 0,
    text: ?*ShellText = null,
    resources: ?*shell.Live = null,
    definitions: sm.Shell = .{},
    failure: ?anyerror = null,

    fn clear(self: *ShellCache, gpa: Allocator) void {
        if (self.resources) |live| live.deinit();
        if (self.text) |text| text.release(gpa);
        self.* = .{};
    }

    fn sync(self: *ShellCache, gpa: Allocator, scene: t.Scene) void {
        if (self.text) |text| {
            if (self.revision != scene.shell_revision or !std.mem.eql(u8, text.path, scene.shell)) self.clear(gpa);
        }
        self.revision = scene.shell_revision;
    }

    fn descriptor(self: *ShellCache, io: Io, gpa: Allocator, scene: t.Scene) !t.Bytes {
        if (self.text) |text| {
            if (text.revision == (scene.shell_descriptor_revision orelse scene.shell_revision)) return text.text;
        }
        const next = try ShellText.load(io, gpa, scene);
        if (self.text) |old| old.release(gpa);
        self.text = next;
        return next.text;
    }

    fn refreshOnMiss(self: *ShellCache, io: Io, gpa: Allocator, scene: t.Scene) !bool {
        const live = self.resources.?;
        switch (try live.refreshOnMiss(scene.shell, &self.definitions)) {
            .unchanged => return false,
            .artwork => return true,
            .catalog => {
                // Catalog invalidation is independent of descriptor reloads.
                // Retained pictures still use the last published policy even
                // if the replacement resources cannot be read.
                live.deinit();
                self.resources = null;
                self.definitions = .{};
                try self.ensure(io, gpa, scene);
                return true;
            },
        }
    }

    fn ensure(self: *ShellCache, io: Io, gpa: Allocator, scene: t.Scene) !void {
        self.sync(gpa, scene);
        _ = try self.descriptor(io, gpa, scene);
        if (self.resources != null) return;
        if (self.failure) |err| return err;
        self.resources = shell.Live.open(io, gpa, scene.shell, .render, &self.definitions) catch |err| {
            // Several scopes may retain old frames after a broken update.
            // Do not parse the same broken catalog once for each of them.
            if (err != error.OutOfMemory and err != error.Canceled and err != error.FileNotFound) self.failure = err;
            return err;
        };
    }
};

pub const Renderer = struct {
    slots: std.array_hash_map.Auto(u32, Slot) = .empty,
    engine: Engine = .{},
    cache: ShellCache = .{},
    bitmap_id: u64 = 0,
    // Balloon pixels and targets outlive the desktop's per-draw arena.
    // Reuse the last page directly while locked, without cloning bitmaps.
    speech_memory: std.heap.ArenaAllocator.State = .{},

    pub fn deinit(self: *Renderer, gpa: Allocator) void {
        self.speech_memory.promote(gpa).deinit();
        self.engine.deinit(gpa);
        self.cache.clear(gpa);
        for (self.slots.values()) |*slot| slot.deinit(gpa);
        self.slots.deinit(gpa);
        self.* = .{};
    }

    fn before(actors: []const t.Actor, lhs: u8, rhs: u8) bool {
        return actors[lhs].scope < actors[rhs].scope;
    }

    pub fn draw(self: *Renderer, io: Io, gpa: Allocator, arena: Allocator, scene: t.Scene) !View {
        var order: [t.max_scopes]u8 = undefined;
        if (scene.actors.len > order.len) return error.TooManyScopes;
        const actors = scene.actors;
        const indices = order[0..actors.len];
        for (indices, 0..) |*slot, i| slot.* = @intCast(i);
        std.mem.sort(u8, indices, actors, before);

        self.cache.sync(gpa, scene);
        // Failed requests stay memoized per slot. A different pose on a
        // subsequent draw can recover from a partial installation.
        self.cache.failure = null;
        if (self.cache.resources) |live| live.beginDraw();
        // An empty directory can acquire its first artwork before the next
        // pose. Keep negative requests per slot, not a permanent empty index.
        defer if (self.cache.resources != null and self.cache.definitions.surfaces.count() == 0) {
            self.cache.clear(gpa);
        };
        // Selections can request a previous Shell. Share its initial render
        // within this draw without displacing the current revision.
        var selected: ShellCache = .{};
        defer selected.clear(gpa);
        if (scene.shell_descriptor_revision != null) _ = try self.cache.descriptor(io, gpa, scene);
        const frames = try arena.alloc(t.Frame, 2 * actors.len);
        const hits = try arena.alloc(HitMap, actors.len);
        var balloon_extents: [t.max_scopes]u32 = @splat(0);
        var sizes: std.ArrayList(Size) = .initBuffer(try arena.alloc(Size, actors.len));
        const user_zoom = std.math.clamp(scene.balloon_scale, 25, max_display_scale);
        var next_online: ?u64 = null;
        var pool = self.speech_memory.promote(gpa);
        defer self.speech_memory = pool.state;
        for (self.slots.values()) |*slot| {
            slot.seen = false;
            if (!scene.balloon_locked) slot.speech = null;
        }
        if (!scene.balloon_locked) _ = pool.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });
        const speech_arena = pool.allocator();
        var embedded: artwork.Budget = .{};
        var speech_slots: t.ScopeMask = 0;
        for (indices, hits, 0..) |actor_index, *map, index| {
            const actor = &actors[actor_index];
            const entry = try self.slots.getOrPut(gpa, actor.scope);
            const slot = entry.value_ptr;
            if (!entry.found_existing) slot.* = .{};
            if (slot.seen) return error.DuplicateScope;
            slot.seen = true;

            const body = &frames[2 * index];
            const speech = &frames[2 * index + 1];
            body.* = .{ .id = .{ .scope = actor.scope } };
            speech.* = .{ .id = .{ .scope = actor.scope, .part = .balloon } };
            map.* = .{};
            // Publish empty windows and hits, but leave the locked picture
            // and its visibility, transform and request intact for restore.
            if (actor.park_shell) continue;
            var request_scene = scene;
            var cache = &self.cache;
            if (actor.selection) |selection| {
                request_scene.shell_locked = scene.shell_locked or selection.retained;
                request_scene.shell = selection.shell;
                request_scene.shell_revision = selection.revision;
                request_scene.render_policy = selection.render_policy;
                if (selection.revision != scene.shell_revision or !std.mem.eql(u8, selection.shell, scene.shell)) {
                    request_scene.shell_descriptor_revision = null;
                    cache = &selected;
                }
            }
            try slot.update(cache, io, gpa, request_scene, actor);

            // A frozen scope can still be displaying the previous Shell.
            // Its descriptor must not become another scope's fallback.
            var descriptor: ?t.Bytes = if (self.cache.text) |text| text.text else null;
            if (actor.selection != null or scene.shell_descriptor_revision == null) {
                if (slot.picture) |*picture| descriptor = picture.metadata.descriptor;
            }
            var bubble: ?balloon.Result = null;
            if (!actor.online) slot.online_since = null;
            if (actor.online and slot.online_since == null) slot.online_since = scene.now_ms;
            if (!scene.balloon_locked and actor.balloon >= 0 and (actor.text.len != 0 or actor.links.len != 0 or actor.wait or actor.marker or actor.online or actor.balloon_sender != null or actor.balloon_number != null)) {
                if (descriptor == null) descriptor = try self.cache.descriptor(io, gpa, scene);
                const facing = balloon.Facing.resolve(descriptor.?, scene.ghost_descriptor, actor.scope, actor.balloon_position, actor.balloon_right);
                // A wheel request is explicit. Otherwise retain the actual
                // first visible row, not the bottom of the growing document.
                const scroll = if (scene.autoscroll or actor.scroll != std.math.maxInt(u32))
                    actor.scroll
                else if (slot.scroll_page == actor.scroll_page) slot.first else 0;
                // Only composited pixels and hit targets survive a repaint lock.
                // Release source images and transformed crops after each scope.
                var scratch = std.heap.ArenaAllocator.init(gpa);
                defer scratch.deinit();
                bubble = renderSpeech(io, speech_arena, &scene, actor, .{
                    .facing = facing,
                    .online_elapsed_ms = scene.now_ms -| (slot.online_since orelse scene.now_ms),
                    .scroll = scroll,
                    .pictures = try artwork.load(io, scratch.allocator(), scene.master, actor.spans, &embedded),
                }) catch |err| switch (err) {
                    error.BalloonNotFound => null,
                    else => return err,
                };
            }
            // A Shell global outranks even a scope-specific Ghost preference.
            const shell_alignment = if (scene.shell_descriptor_revision == null and slot.picture != null)
                slot.picture.?.shell_alignment
            else
                desktopAlignment(descriptor orelse "", actor.scope, .shell);
            body.desktop_alignment = switch (scene.drag.movement) {
                .ghost => actor.desktop_alignment orelse shell_alignment orelse desktopAlignment(scene.ghost_descriptor, actor.scope, .ghost) orelse .auto,
                .free => .free,
                .limited => .bottom,
            };
            body.default_position = actor.default_position;
            const scale = slot.scale;
            const collapsed = scale.x == 0 or scale.y == 0;
            const visible = slot.visible();
            if (!visible) {
                if (slot.picture) |*picture| picture.clearAnnotation(gpa);
            }
            if (!visible and bubble == null and slot.speech == null) continue;

            // A hidden Shell can still supply the placement geometry of its Balloon.
            const character: sm.Canvas = if (slot.picture) |*picture|
                try picture.display(gpa, self, if (collapsed) .{} else scale, slot.alpha)
            else
                .{ .bitmap = .{ .width = 0, .height = 0, .pixels = &.{} } };
            const meta = if (slot.picture) |*picture| picture.metadata else &shell.Metadata{};
            map.metadata = meta;
            map.flip_x = scale.x < 0;
            map.flip_y = scale.y < 0;
            body.origin = .{ .x = character.x, .y = character.y };
            if (visible) {
                body.bitmap = character.bitmap;
                body.bitmap_id = slot.picture.?.variant.?.id;
                if (request_scene.shell_locked) {
                    body.surface_base = slot.displayed_base;
                } else {
                    const base = slot.picture.?.referenceBase(descriptor.?, if (actor.selection == null) scene.shell_descriptor_revision else null, scene.ghost_descriptor);
                    const axes = slot.picture.?.variant.?.scale;
                    slot.pivot_shift = .{};
                    if (!request_scene.render_policy.ignore_seriko_move and
                        (meta.window_scale.x != 1 or meta.window_scale.y != 1))
                    {
                        const normal = fit(slot.picture.?.canvas.bitmap, actor.scaling.effective(std.math.clamp(scene.shell_scale, 25, max_display_scale)));
                        slot.pivot_shift = .{
                            .x = pivotShift(base.x, meta.width, normal.x, axes.x, true),
                            .y = pivotShift(base.y, meta.height, normal.y, axes.y, false),
                        };
                    }
                    if (base.x != null or base.y != null) {
                        // Negative canvas origins add padding before surface (0,0).
                        body.surface_base = .{
                            .x = baseAxis(base.x, axes.x, character.x, character.bitmap.width, character.bitmap.width / 2),
                            .y = baseAxis(base.y, axes.y, character.y, character.bitmap.height, character.bitmap.height),
                        };
                    }
                    slot.displayed_base = body.surface_base;
                }
                body.origin.x +|= slot.pivot_shift.x;
                body.origin.y +|= slot.pivot_shift.y;
                if (actor.selection) |selection| {
                    body.select_epoch = selection.epoch;
                    body.locked = true;
                }
                try slot.picture.?.annotate(gpa, self, body, .{
                    .mode = scene.collision_mode,
                    .flip_x = map.flip_x,
                    .flip_y = map.flip_y,
                    .selecting = actor.selection != null,
                    .rect = if (actor.selection) |selection| selection.rect else null,
                });
            }
            var size: Size = .{
                .scope = actor.scope,
                .width = if (visible) meta.width else 0,
                .height = if (visible) meta.height else 0,
            };
            if (bubble) |b| {
                if (actor.speech.serial != 0 and !actor.speech_hidden) speech_slots |= @as(t.ScopeMask, 1) << @intCast(actor_index);
                if (b.online_after_ms) |delay| {
                    const due = scene.now_ms +| delay;
                    next_online = @min(next_online orelse due, due);
                }
                const balloon_scale = balloon.geometry.displayPercent(user_zoom, scene.display_dpi, b.geometry.dpi);
                const percent = displayScale(b.canvas.bitmap, balloon_scale);
                const bitmap = try transform(&self.engine, gpa, speech_arena, b.canvas.bitmap, Axes.uniform(percent), 255);
                const basis = if (b.body_size) |art_size| sm.Bitmap{
                    .width = @intCast(@max(1, try scaled(art_size.x, percent))),
                    .height = @intCast(@max(1, try scaled(art_size.y, percent))),
                    .pixels = &.{},
                } else bitmap;
                const geo = try placementGeometry(b.geometry, b.geometry.offset, percent);
                var options: positioning.LiveOptions = .{};
                if (slot.picture) |*picture| options.base = .{
                    .width = meta.layout.base_width,
                    .height = meta.layout.base_height,
                    .scale = picture.variant.?.scale,
                };
                try alternatePlacement(&options, &b, balloon_scale);
                const placement = try positioning.live(descriptor.?, scene.ghost_descriptor, meta.surface, actor, b.id, character, basis, geo, options);
                speech.bitmap = bitmap;
                if (actor.editor) |editor| speech.editor_position = editor.position;
                speech.origin = try balloonOrigin(body.origin, placement.point);
                if (b.body_size != null) {
                    const x = try scaled(b.canvas.x, percent);
                    const y = try scaled(b.canvas.y, percent);
                    speech.balloon_body = .{ .x = -x, .y = -y, .w = @intCast(basis.width), .h = @intCast(basis.height) };
                    speech.origin.x +|= x;
                    speech.origin.y +|= y;
                }
                speech.balloon_limit = geo.limit;
                if (placement.alternate) |alt| {
                    speech.alternate = try balloonOrigin(body.origin, alt);
                    if (options.alternate) |other| {
                        speech.alternate_limit = b.alternate.?.limit;
                        if (speech.balloon_body != null or bitmap.width != other.bitmap.width or bitmap.height != other.bitmap.height)
                            speech.alternate_size = .{ .x = @intCast(other.bitmap.width), .y = @intCast(other.bitmap.height) };
                    }
                }
                speech.locked = placement.locked;
                speech.right = placement.right;
                self.bitmap_id += 1;
                speech.bitmap_id = self.bitmap_id;
                slot.first = b.page.first;
                slot.scroll_page = actor.scroll_page;
                slot.speech = .{
                    .frame = speech.*,
                    .canvas_origin = .{ .x = b.canvas.x, .y = b.canvas.y },
                    .width = b.canvas.bitmap.width,
                    .height = b.canvas.bitmap.height,
                    .targets = try Target.collect(speech_arena, &b, actor),
                    .link_revision = actor.link_revision,
                    .buttons = b.buttons,
                    .editor_height = b.editor_height,
                    .editor_page = b.editor_page,
                    .editor_serial = if (actor.editor) |editor| editor.serial else 0,
                    .lines = b.page.lines,
                    .visible = b.page.visible,
                };
            }
            if (slot.speech) |held| {
                speech.* = held.frame;
                // Suppress only the user's offset, even during a rendering
                // lock. Never bake this switch into the cached script state.
                if (!scene.drag.balloon_correction) speech.locked = true;
                map.balloon_width = held.width;
                map.balloon_height = held.height;
                map.balloon_origin = held.canvas_origin;
                map.targets = held.targets;
                map.link_revision = held.link_revision;
                map.buttons = held.buttons;
                map.editor_height = held.editor_height;
                map.editor_serial = held.editor_serial;
                size.scroll_page = slot.scroll_page;
                size.first = slot.first;
                size.lines = held.lines;
                size.visible = held.visible;
                size.editor_page = held.editor_page;
                if (held.editor_height == 0) size.inline_editor = held.editor_serial;
                balloon_extents[actor_index] = @max(held.width, held.height);
            }
            sizes.appendAssumeCapacity(size);
        }
        var i = self.slots.count();
        while (i > 0) {
            i -= 1;
            const slot = &self.slots.values()[i];
            if (!slot.seen) {
                slot.deinit(gpa);
                self.slots.swapRemoveAt(i);
            }
        }
        return .{ .frames = frames, .sizes = sizes.items, .hits = hits, .balloon_extents = balloon_extents, .speech_slots = speech_slots, .next_online = next_online };
    }
};

const testing = std.testing;
const red = sm.Pixel{ .r = 255, .g = 0, .b = 0, .a = 255 };
const blue = sm.Pixel{ .r = 0, .g = 0, .b = 255, .a = 255 };

fn swatch(a: Allocator, dir: Io.Dir, name: t.Bytes, w: u32, h: u32, color: sm.Pixel) !void {
    const bitmap = try sm.Bitmap.init(a, w, h);
    @memset(bitmap.pixels, color);
    try dir.writeFile(testing.io, .{ .sub_path = name, .data = try image.encode(a, bitmap) });
}

test "resident Balloon captions survive a talk and a frozen frame without becoming inline text" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data =
        \\use_self_alpha,1
        \\sstpmessage.x,4
        \\sstpmessage.y,50
        \\number.x,190
        \\number.y,72
        \\sstpmarker.x,0
        \\sstpmarker.y,40
    });
    try swatch(a, tmp.dir, "balloons0.png", 200, 96, blue);
    try swatch(a, tmp.dir, "sstpk.png", 3, 3, red);
    var player = @import("player.zig").Player.init(testing.allocator, 0, null);
    defer player.deinit();
    try player.start("\\1\\![set,balloonmarker,Mail]\\![set,balloonnum,file,1,5]", false, 0);
    _ = try player.step(0);
    try player.start("\\_q\\0same\\1same", false, 1);
    _ = try player.step(1);
    const actors = try player.actors(a);
    var data: @import("relay.zig").Snapshot = .{
        .memory = .init(testing.allocator),
        .generation = 1,
        .shell = .{ .name = "", .path = "" },
        .balloon = .{ .name = "Paper", .path = path },
        .scene = .{ .actors = actors, .shell = "", .balloon = path },
    };
    defer data.memory.deinit();
    try data.freeze(actors);
    try player.start("\\_q\\1\\![set,balloonmarker]\\![set,balloonnum,,,]same", false, 2);
    _ = try player.step(2);
    const cleared = try player.actors(a);
    try testing.expect(!actors[1].marker);
    const expected = try balloon.render(io, a, path, 0, .{ .scope = 1, .text = "same", .sender = "Mail", .number = "file 1/5" });
    const plain = try renderSpeech(io, a, &data.scene, &actors[0], .{});
    const shown = try renderSpeech(io, a, &data.scene, &actors[1], .{});
    const removed = try renderSpeech(io, a, &data.scene, &cleared[1], .{});
    try testing.expectEqual(red, shown.canvas.bitmap.at(0, 40).*);
    try testing.expectEqualSlices(sm.Pixel, expected.canvas.bitmap.pixels, shown.canvas.bitmap.pixels);
    try testing.expectEqualSlices(sm.Pixel, plain.canvas.bitmap.pixels, removed.canvas.bitmap.pixels);
    try testing.expectEqual(plain.page.runs[0].bounds, shown.page.runs[0].bounds);
    data.scene.balloon = "";
    const builtin = try renderSpeech(io, a, &data.scene, &actors[1], .{});
    const builtin_plain = try renderSpeech(io, a, &data.scene, &cleared[1], .{});
    try testing.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(builtin.canvas.bitmap.pixels), std.mem.sliceAsBytes(builtin_plain.canvas.bitmap.pixels)));
}

test "screen properties use the rendered Shell and Ghost base per axis after scaling" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try swatch(a, tmp.dir, "surface0.png", 100, 200, blue);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "sakura.defaultx,10\nchar12.defaulty,7\n" });
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var scene: t.Scene = .{
        .actors = &.{ .{ .surface = 0 }, .{ .scope = 12, .surface = 0 } },
        .shell = try tmp.dir.realPathFileAlloc(io, ".", a),
        .balloon = "",
        .alpha = "full",
        .ghost_descriptor = "sakura.defaultx,99\nsakura.defaulty,20\n",
    };
    const rt = @import("session/properties.zig");
    var props: rt.Properties = .{};
    defer props.deinit(testing.allocator);
    const identity = t.Identity{ .name = "Test", .sakura = "A", .id = "A", .shell = .{ .name = "Shell", .path = scene.shell }, .balloon = .{ .name = "", .path = "" } };
    const Case = struct { scale: u32, reload: bool = false, expected: t.Bytes };
    for ([_]Case{
        .{ .scale = 100, .expected = "40,60/80,47/30,40,130,240" },
        .{ .scale = 200, .expected = "50,80/130,54/30,40,230,440" },
        .{ .scale = 200, .reload = true, .expected = "110,80/130,440/30,40,230,440" },
    }) |case| {
        scene.shell_scale = case.scale;
        if (case.reload) {
            try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "sakura.defaultx,40\n" });
            scene.shell_descriptor_revision = 1;
        }
        const view = try renderer.draw(io, testing.allocator, a, scene);
        var sample: @import("desktop/screen.zig").Storage = .{};
        for ([_]usize{ 0, 2 }) |idx| {
            const frame = view.frames[idx];
            const bitmap = frame.bitmap.?;
            sample.addWindow(.{ .scope = frame.id.scope, .surface_base = frame.surface_base, .rect = .{ .x = 30, .y = 40, .w = @intCast(bitmap.width), .h = @intCast(bitmap.height) } }, 1);
        }
        props.windows = sample.view().windows;
        var player = @import("player.zig").Player.init(testing.allocator, 0, 0);
        defer player.deinit();
        const vars = try props.variables(io, a, identity, .{}, "", .{ .player = &player });
        const script = "%property[currentghost.scope(0).x],%property[currentghost.scope(0).y]/%property[currentghost.scope(12).x],%property[currentghost.scope(12).y]/%property[currentghost.scope(0).rect]";
        try testing.expectEqualStrings(case.expected, try @import("sakura/translate.zig").expand(a, script, vars));
    }

    // Selection owns the displayed pose even after the repaint lock is lifted.
    // In particular the bitmap predates the latest descriptor-derived base.
    var pinned = scene.actors[0];
    pinned.selection = .{ .epoch = 1, .retained = true, .shell = "", .revision = 0 };
    scene.actors = &.{pinned};
    scene.selection_epoch = 1;
    for ([_]bool{ true, false }) |locked| {
        scene.shell_locked = locked;
        const frozen = try renderer.draw(io, testing.allocator, a, scene);
        try testing.expectEqual(t.Point{ .x = 80, .y = 40 }, frozen.frames[0].surface_base.?);
    }
}

test "SERIKO scaling multiplies the rendered pose, script and user zoom without moving logical hits" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    try swatch(a, tmp.dir, "surface0.png", 40, 20, red);
    try swatch(a, tmp.dir, "surface1.png", 10, 20, blue);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\point.basepos.x,20
        \\collision0,30,0,40,20,Rim
        \\animation1.interval,bind
        \\animation1.pattern0,add,1,0,30,0
        \\animation2.interval,none
        \\animation2.pattern0,scaling,0,0,92.5,100
        \\animation2.pattern1,scaling,0,20,100,100
        \\animation3.interval,never
        \\animation3.pattern0,scaling,999,0,200,50
        \\}
    });
    var cursors = [_]sm.Frame{ .{ .animation = 2, .pattern = 0 }, .{ .animation = 3, .pattern = 0 } };
    var actor = t.Actor{ .surface = 0, .binds = &.{1}, .frames = &cursors, .scaling = .{ .x = 8000, .y = 16000 } };
    var scene: t.Scene = .{ .actors = (&actor)[0..1], .shell = dir, .balloon = "", .shell_scale = 125, .alpha = "full" };
    var renderer: Renderer = .{};
    defer renderer.deinit(gpa);
    const view = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(74, view.frames[0].bitmap.?.width);
    try testing.expectEqual(20, view.frames[0].bitmap.?.height);
    try testing.expectEqual(37, view.frames[0].surface_base.?.x);
    // The pre-animation size is 40x40. Scale about the supplied base X
    // and the default bottom, not the window's top-left corner.
    try testing.expectEqual(t.Point{ .x = -17, .y = 20 }, view.frames[0].origin);
    try testing.expectEqual(blue, view.frames[0].bitmap.?.at(70, 6).*);
    try testing.expectEqualStrings("Rim", view.hit(.{}, .{ .x = 70, .y = 6 }).region.name);
    try testing.expectEqual(40, view.sizes[0].width);

    scene.render_policy.ignore_seriko_move = true;
    const still = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(40, still.frames[0].bitmap.?.width);
    try testing.expectEqual(40, still.frames[0].bitmap.?.height);
    try testing.expectEqual(t.Point{}, still.frames[0].origin);
    scene.render_policy.ignore_seriko_move = false;
    scene.shell_locked = true;
    try testing.expectEqual(40, (try renderer.draw(io, gpa, a, scene)).frames[0].bitmap.?.width);
    scene.shell_locked = false;
    try testing.expectEqual(74, (try renderer.draw(io, gpa, a, scene)).frames[0].bitmap.?.width);
    cursors[0].pattern = 1;
    try testing.expectEqual(80, (try renderer.draw(io, gpa, a, scene)).frames[0].bitmap.?.width);
    actor.frames = &.{};
    try testing.expectEqual(40, (try renderer.draw(io, gpa, a, scene)).frames[0].bitmap.?.width);
}

test "an animation zoom retains its pivot across lock and uses unscaled coordinates for static hit regions" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    try swatch(a, tmp.dir, "surface0.png", 40, 10, red);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\point.basepos.x,8
        \\point.basepos.y,4
        \\collision0,28,0,40,10,Edge
        \\animation1.interval,never
        \\animation1.pattern0,scaling,0,0,50,200
        \\}
    });
    const frames = [_]sm.Frame{.{ .animation = 1, .pattern = 0 }};
    const selection = sm.Selection{ .frames = &frames };
    var meta: shell.Metadata = .{};
    const still = try shell.renderWithOptions(io, a, dir, 0, selection, .{ .alpha = "full", .metadata = &meta, .output = gpa });
    defer gpa.free(still.bitmap.pixels);
    try testing.expectEqual(20, still.bitmap.width);
    try testing.expectEqualStrings("Edge", meta.hit(30, 4).name);
    const logical = try shell.renderWithOptions(io, a, dir, 0, selection, .{ .alpha = "full", .logical = true });
    try testing.expectEqual(40, logical.bitmap.width);
    try testing.expectEqual(10, logical.bitmap.height);
    var renderer: Renderer = .{};
    defer renderer.deinit(gpa);
    var scene: t.Scene = .{ .actors = &.{.{ .frames = &frames }}, .shell = dir, .balloon = "", .alpha = "full" };
    const animated = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(t.Point{ .x = 4, .y = -4 }, animated.frames[0].origin);
    try testing.expectEqualStrings("Edge", animated.hit(.{}, .{ .x = 15, .y = 7 }).region.name);
    scene.shell_locked = true;
    scene.actors = &.{.{}};
    const locked = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(animated.frames[0].origin, locked.frames[0].origin);
    try testing.expectEqual(animated.frames[0].bitmap_id, locked.frames[0].bitmap_id);
    // A small source can have a large legal scale while still fitting the
    // resampling limit. The intermediate percentage must not wrap.
    const axes = fit(.{ .width = 1, .height = 1, .pixels = &.{} }, .{ .x = 25000000, .y = 25000000 });
    try testing.expectEqual(25000000, axes.x);
}

test "surface base position overrides only the supplied descriptor axis at actual shell scale" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try swatch(a, tmp.dir, "surface0.png", 20, 30, blue);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "surfaces.txt", .data = "surface0\n{\npoint.basepos.x,3\n}\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "descript.txt", .data = "sakura.defaultx,7\nsakura.defaulty,8\n" });
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var scene = t.Scene{ .actors = &.{.{}}, .shell = try tmp.dir.realPathFileAlloc(testing.io, ".", a), .balloon = "", .alpha = "full", .shell_scale = 200 };
    const result = try renderer.draw(testing.io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{ .x = 6, .y = 16 }, result.frames[0].surface_base.?);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "descript.txt", .data = "sakura.defaultx,12\nsakura.defaulty,10\n" });
    scene.shell_descriptor_revision = 1;
    const updated = try renderer.draw(testing.io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{ .x = 6, .y = 20 }, updated.frames[0].surface_base.?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "descript.txt", .data = "" });
    scene.shell_descriptor_revision = 2;
    scene.ghost_descriptor = "sakura.defaulty,5\n";
    const inherited = try renderer.draw(testing.io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{ .x = 6, .y = 10 }, inherited.frames[0].surface_base.?);
    scene.ghost_descriptor = "sakura.defaulty,9\n";
    const ghost = try renderer.draw(testing.io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{ .x = 6, .y = 18 }, ghost.frames[0].surface_base.?);
    try testing.expectEqual(result.frames[0].bitmap_id, ghost.frames[0].bitmap_id);
}

test "overflowing optional base coordinates do not hide scaled surfaces or discard the valid axis" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try swatch(a, tmp.dir, "surface0.png", 20, 30, blue);
    try swatch(a, tmp.dir, "surface1.png", 20, 30, blue);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "surfaces.txt", .data =
        \\surface0
        \\{
        \\point.basepos.x,2147483647
        \\point.basepos.y,9
        \\}
        \\surface1
        \\{
        \\point.basepos.x,3
        \\point.basepos.y,-2147483648
        \\}
    });
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const scene = t.Scene{ .actors = &.{ .{}, .{ .scope = 1, .surface = 1 } }, .shell = try tmp.dir.realPathFileAlloc(testing.io, ".", a), .balloon = "", .alpha = "full", .shell_scale = 200 };
    const result = try renderer.draw(testing.io, testing.allocator, a, scene);
    try testing.expectEqual(40, result.frames[0].bitmap.?.width);
    try testing.expectEqual(t.Point{ .x = 20, .y = 18 }, result.frames[0].surface_base.?);
    try testing.expectEqual(t.Point{ .x = 6, .y = 60 }, result.frames[2].surface_base.?);
}

test "Balloon live overlays keep scaled arrow hits aligned and stop ticking under repaint lock" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,full\ndpi,144\nwindowposition.limit,0\noverlay_outside_balloon,1\nonlinemarker.x,--4\nonlinemarker.y,4\nonlinemarker.interval,40\narrow1.x,30\narrow1.y,18\n" });
    try swatch(a, tmp.dir, "balloons0.png", 96, 44, blue);
    try swatch(a, tmp.dir, "online0.png", 6, 5, red);
    try swatch(a, tmp.dir, "online1.png", 6, 5, blue);
    try swatch(a, tmp.dir, "arrow1.png", 7, 8, red);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var state: t.Scene = .{ .actors = &.{.{ .surface = -1, .online = true, .text = "A\nB\nC", .scroll = 0 }}, .shell = path, .balloon = path, .now_ms = 100, .display_dpi = 96, .balloon_scale = 150 };
    const first = try renderer.draw(io, testing.allocator, a, state);
    try testing.expectEqual(150, first.next_online.?);
    try testing.expectEqual(100, first.frames[1].bitmap.?.width);
    try testing.expectEqual(red, first.frames[1].bitmap.?.at(0, 4).*);
    try testing.expect(!first.frames[1].balloon_limit);
    try testing.expectEqual(.down, first.hit(.{ .part = .balloon }, .{ .x = 34, .y = 20 }).scroll_arrow.?);
    state.now_ms = 155;
    const second = try renderer.draw(io, testing.allocator, a, state);
    try testing.expectEqual(200, second.next_online.?);
    try testing.expectEqual(blue, second.frames[1].bitmap.?.at(0, 4).*);
    state.now_ms = 200;
    state.balloon_locked = true;
    const locked = try renderer.draw(io, testing.allocator, a, state);
    try testing.expect(locked.next_online == null);
    try testing.expectEqual(blue, locked.frames[1].bitmap.?.at(0, 4).*);
    state.balloon_locked = false;
    state.display_dpi = 192;
    const scaled_view = try renderer.draw(io, testing.allocator, a, state);
    try testing.expectEqual(200, scaled_view.frames[1].bitmap.?.width);
    try testing.expectEqual(.down, scaled_view.hit(.{ .part = .balloon }, .{ .x = 69, .y = 41 }).scroll_arrow.?);
}

test "online mode paints the primary balloon without text, including packs without online artwork" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\nonlinemarker.x,11\nonlinemarker.y,23\n" });
    try swatch(a, tmp.dir, "balloons0.png", 100, 70, blue);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var scene: t.Scene = .{ .actors = &.{.{ .surface = -1, .online = true }}, .shell = path, .balloon = path };
    const missing = try renderer.draw(io, testing.allocator, a, scene);
    const fallback_pixel = missing.frames[1].bitmap.?.at(11, 23).*;
    try testing.expect(!std.meta.eql(fallback_pixel, blue));
    try tmp.dir.writeFile(io, .{ .sub_path = "online0.png", .data = "\x89PNG\r\n\x1a\n" });
    try testing.expectError(error.InvalidPng, balloon.render(io, a, path, 0, .{ .online = 0 }));
    const damaged = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(fallback_pixel, damaged.frames[1].bitmap.?.at(11, 23).*);
    try swatch(a, tmp.dir, "online0.png", 3, 3, red);
    const marked = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(red, marked.frames[1].bitmap.?.at(11, 23).*);
    scene.balloon = "";
    const plain = try renderer.draw(io, testing.allocator, a, scene);
    const bitmap = plain.frames[1].bitmap.?;
    try testing.expect(!std.meta.eql(bitmap.at(20, 145).*, bitmap.at(10, 145).*));
    scene.actors = &.{.{ .surface = -1 }};
    try testing.expect((try renderer.draw(io, testing.allocator, a, scene)).frames[1].bitmap == null);
}

test "scene resolves desktop alignment by scope, with Shell globals above Ghost overrides" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try swatch(a, tmp.dir, "surface0.png", 2, 3, blue);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var scene: t.Scene = .{
        .actors = &.{ .{}, .{ .scope = 1 }, .{ .scope = 2 }, .{ .scope = 12 } },
        .shell = try tmp.dir.realPathFileAlloc(io, ".", a),
        .balloon = "",
        .alpha = "full",
        .ghost_descriptor =
        \\sakura.seriko.alignmenttodesktop,free
        \\kero.seriko.alignmenttodesktop,bottom
        \\char12.seriko.alignmenttodesktop,osuwari,--target=active
        \\seriko.alignmenttodesktop,top
        ,
    };
    const ghost = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(.free, ghost.frames[0].desktop_alignment);
    try testing.expectEqual(.bottom, ghost.frames[2].desktop_alignment);
    try testing.expectEqual(.top, ghost.frames[4].desktop_alignment);
    try testing.expectEqual(.auto, ghost.frames[6].desktop_alignment);

    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data =
        \\sakura.seriko.alignmenttodesktop,free
        \\seriko.alignmenttodesktop,bottom
        \\char12.seriko.alignmenttodesktop, TOP
        \\kero.seriko.alignmenttodesktop,free
        \\char2.seriko.alignmenttodesktop,default
    });
    scene.shell_revision += 1;
    const skin = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(.bottom, skin.frames[0].desktop_alignment);
    try testing.expectEqual(.free, skin.frames[2].desktop_alignment);
    try testing.expectEqual(.auto, skin.frames[4].desktop_alignment);
    try testing.expectEqual(.top, skin.frames[6].desktop_alignment);

    try tmp.dir.deleteFile(io, "descript.txt");
    scene.shell_revision += 1;
    scene.ghost_descriptor = "";
    const cleared = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(.auto, cleared.frames[0].desktop_alignment);
}

test "movement menu overrides all four drag edges without losing script targets or Balloon follow" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\n" });
    try swatch(a, tmp.dir, "surface0.png", 20, 32, blue);
    try swatch(a, tmp.dir, "balloons0.png", 80, 60, blue);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var bridge: @import("relay.zig").Bridge = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .config = .{ .base = path, .identity = undefined, .headless = false, .trace = false },
        .jobs = .empty,
    };
    defer bridge.deinit();
    const area = t.Area{ .x = -800, .y = -100, .w = 800, .h = 600 };
    var layout = @import("preview/placement.zig").Layout{ .bridge = &bridge, .area = area, .primary = area };
    var actors = [_]t.Actor{.{ .wait = true, .balloon_position = .{ .alignment = .right } }};
    var scene = t.Scene{ .actors = &actors, .shell = path, .balloon = path, .alpha = "full" };
    const target = t.Point{ .x = -430, .y = -57 };
    const edges = [_]t.DesktopAlignment{ .left, .top, .right, .bottom };
    const expected = [_]t.Point{ .{ .x = -800, .y = -57 }, .{ .x = -430, .y = -100 }, .{ .x = -20, .y = -57 }, .{ .x = -430, .y = 468 } };
    for (edges, expected) |edge, dock| {
        actors[0].desktop_alignment = edge;
        scene.drag.movement = .ghost;
        const normal = try renderer.draw(testing.io, testing.allocator, a, scene);
        layout.sync(normal.frames, &.{}, false, false, 0);
        try testing.expect(layout.reposition(normal.frames, .{}, target, area, 1));
        try testing.expectEqual(dock, normal.frames[0].position);
        scene.drag.movement = .free;
        const free = try renderer.draw(testing.io, testing.allocator, a, scene);
        layout.sync(free.frames, &.{}, false, false, 2);
        try testing.expect(layout.reposition(free.frames, .{}, target, area, 3));
        try testing.expectEqual(target, free.frames[0].position);
    }
    actors[0].desktop_alignment = .free;
    scene.drag.movement = .limited;
    const limited = try renderer.draw(testing.io, testing.allocator, a, scene);
    layout.sync(limited.frames, &.{}, false, false, 4);
    try testing.expect(layout.reposition(limited.frames, .{}, target, area, 5));
    try testing.expectEqual(t.Point{ .x = -430, .y = 468 }, limited.frames[0].position);
    const bubble = limited.frames[1].id;
    try testing.expect(layout.reposition(limited.frames, bubble, .{ .x = -340, .y = 380 }, area, 6));
    scene.drag.balloon_correction = false;
    scene.balloon_locked = true;
    const held = try renderer.draw(testing.io, testing.allocator, a, scene);
    layout.sync(held.frames, &.{.{ .scope = 0, .serial = 1, .base = .global, .x = -400, .y = 80 }}, false, false, 7);
    try testing.expectEqual(t.Point{ .x = -400, .y = 80 }, held.frames[0].position);
    try testing.expect(!layout.reposition(held.frames, bubble, target, area, 8));
    try testing.expectEqual(-400 + held.frames[1].origin.x, held.frames[1].position.x);
    try testing.expectEqual(80 + held.frames[1].origin.y, held.frames[1].position.y);
    scene.drag.balloon_correction = true;
    const resumed = try renderer.draw(testing.io, testing.allocator, a, scene);
    layout.sync(resumed.frames, &.{}, false, false, 9);
    try testing.expectEqual(t.Point{ .x = -310, .y = -8 }, resumed.frames[1].position);
}

test "scripted surface opacity changes hits and alignment independently across talks" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try swatch(a, tmp.dir, "surface0.png", 2, 3, blue);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "descript.txt", .data = "sakura.seriko.alignmenttodesktop,right\n" });
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var player = @import("player.zig").Player.init(testing.allocator, 0, 0);
    defer player.deinit();
    try player.start("\\![set,alignmentondesktop,left]\\![set,alpha,0]\\1\\![set,alignmenttodesktop,free]\\![set,alpha,50]", false, 0);
    _ = try player.step(0);
    var scene: t.Scene = .{
        .actors = try player.actors(a),
        .shell = try tmp.dir.realPathFileAlloc(testing.io, ".", a),
        .balloon = "",
        .alpha = "full",
    };
    const first = try renderer.draw(testing.io, testing.allocator, a, scene);
    try testing.expectEqual(.left, first.frames[0].desktop_alignment);
    try testing.expectEqual(.free, first.frames[2].desktop_alignment);
    try testing.expectEqual(0, first.frames[0].bitmap.?.at(0, 0).a);
    try testing.expectEqual(.empty, first.hit(.{}, .{}).part);
    try testing.expectEqual(128, first.frames[2].bitmap.?.at(0, 0).a);
    try testing.expectEqual(.shell, first.hit(.{ .scope = 1 }, .{}).part);

    try player.start("\\![set,alpha,100]\\![set,alignmenttodesktop,default]\\1\\![set,alpha,101]\\![set,alignmentondesktop,bad]", false, 1);
    _ = try player.step(1);
    try player.start("\\![set,alpha,0]\\1\\![set,alignmenttodesktop,bottom]", true, 2);
    _ = try player.step(2);
    scene.actors = try player.actors(a);
    const restored = try renderer.draw(testing.io, testing.allocator, a, scene);
    try testing.expectEqual(.right, restored.frames[0].desktop_alignment);
    try testing.expectEqual(255, restored.frames[0].bitmap.?.at(0, 0).a);
    try testing.expectEqual(.shell, restored.hit(.{}, .{}).part);
    try testing.expectEqual(.free, restored.frames[2].desktop_alignment);
    try testing.expectEqual(128, restored.frames[2].bitmap.?.at(0, 0).a);
}

test "scene retains the active descriptor and recovers from a broken catalog on the next pose" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try swatch(a, tmp.dir, "surface0.png", 2, 1, red);
    try swatch(a, tmp.dir, "surface2.png", 3, 1, blue);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data = "surface0\n{\ncollision0,0,0,1,1,Old\n}\n" });
    var renderer: Renderer = .{};
    defer renderer.deinit(gpa);
    var actors = [_]t.Actor{.{}};
    var scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = "", .alpha = "full" };
    _ = try renderer.draw(io, gpa, a, scene);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "seriko.alignmenttodesktop,top\n" });
    scene.shell_descriptor_revision = 1;
    const before = try renderer.draw(io, gpa, a, scene);
    const id = before.frames[0].bitmap_id;
    for ([_]t.Bytes{ "surfaces.txt", "descript.txt" }) |name| {
        const file = try tmp.dir.createFile(io, name, .{});
        defer file.close(io);
        try file.setLength(io, 1 << 30);
    }
    actors[0].surface = 1;
    const broken = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(id, broken.frames[0].bitmap_id);
    try testing.expectEqual(.top, broken.frames[0].desktop_alignment);
    try testing.expectEqualStrings("Old", broken.hit(.{}, .{}).region.name);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data = "surface2\n{\ncollision0,0,0,1,1,New\n}\n" });
    actors[0].surface = 2;
    const repaired = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(blue, repaired.frames[0].bitmap.?.at(0, 0).*);
    try testing.expectEqual(.top, repaired.frames[0].desktop_alignment);
    try testing.expectEqualStrings("New", repaired.hit(.{}, .{}).region.name);
}

test "scene discovers a declared pose in a changed subdirectory after an earlier scope missed" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "parts");
    try swatch(a, tmp.dir, "parts/base.png", 1, 1, red);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\surface0
        \\{
        \\element0,overlay,parts/base.png,0,0
        \\}
        \\surface1
        \\{
        \\element0,overlay,parts/part.png,0,0
        \\}
    });
    try tmp.dir.setTimestamps(io, "parts", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 } } });
    var renderer: Renderer = .{};
    defer renderer.deinit(gpa);
    var actors = [_]t.Actor{ .{}, .{ .scope = 2, .surface = -1 } };
    const scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = "", .alpha = "full" };
    _ = try renderer.draw(io, gpa, a, scene);
    try swatch(a, tmp.dir, "parts/part.png", 2, 1, blue);
    actors[0].surface = 99;
    actors[1].surface = 1;
    const after = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(red, after.frames[0].bitmap.?.at(0, 0).*);
    try testing.expect(after.frames[2].bitmap != null);
    try testing.expectEqual(blue, after.frames[2].bitmap.?.at(0, 0).*);
}

test "scene includes a late implicit base beneath element one" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try swatch(a, tmp.dir, "surface0.png", 1, 1, red);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data = "surface1\n{\nelement1,overlay,surface0.png,0,0\n}\n" });
    try tmp.dir.setTimestamps(io, ".", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 } } });
    var renderer: Renderer = .{};
    defer renderer.deinit(gpa);
    var actors = [_]t.Actor{.{}};
    const scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = "", .alpha = "full" };
    _ = try renderer.draw(io, gpa, a, scene);
    try swatch(a, tmp.dir, "surface1.png", 2, 1, blue);
    actors[0].surface = 1;
    const after = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, blue }, after.frames[0].bitmap.?.pixels);
}

test "scene shares source artwork across scopes and retains independent hit masks through a failed reload" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try swatch(a, tmp.dir, "part.png", 2, 1, red);
    try swatch(a, tmp.dir, "mask.png", 1, 1, blue);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\surface2-3
        \\{
        \\element0,overlay,part.png,0,0
        \\collisionex0,Eye,region,mask.png,0,0,255
        \\}
        \\char2.collisionoption
        \\{
        \\nodrag0,Eye
        \\}
    });
    var renderer: Renderer = .{};
    defer renderer.deinit(gpa);
    var actors = [_]t.Actor{ .{ .scope = 2, .surface = 2 }, .{ .scope = 3, .surface = -1 } };
    var scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = "", .alpha = "full" };
    _ = try renderer.draw(io, gpa, a, scene);
    try swatch(a, tmp.dir, "part.png", 2, 1, blue);
    try swatch(a, tmp.dir, "mask.png", 1, 1, red);
    actors[1].surface = 3;
    const shared = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(red, shared.frames[2].bitmap.?.at(0, 0).*);
    try testing.expectEqualStrings("Eye", shared.hit(.{ .scope = 3 }, .{}).region.name);
    // Scope 2 keeps its old picture and mask; scope 3 takes the new revision.
    actors[0].surface = 4;
    scene.shell_revision += 1;
    const next = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(blue, next.frames[2].bitmap.?.at(0, 0).*);
    try testing.expectEqualStrings("", next.hit(.{ .scope = 3 }, .{}).region.name);
    const old = next.hit(.{ .scope = 2 }, .{}).region;
    try testing.expectEqualStrings("Eye", old.name);
    try testing.expect(old.nodrag);
}

test "scene refreshes cached artwork and hits when an installation replaces the current shell" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var scene: t.Scene = .{ .actors = &.{.{}}, .shell = path, .balloon = "", .alpha = "full" };
    try swatch(a, tmp.dir, "surface0.png", 2, 2, blue);
    const before = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(blue, before.frames[0].bitmap.?.at(0, 0).*);
    const same = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(before.frames[0].bitmap_id, same.frames[0].bitmap_id);
    try swatch(a, tmp.dir, "surface0.png", 2, 2, red);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data = "surface0\n{\ncollision0,0,0,1,1,New\n}\n" });
    scene.shell_revision += 1;
    const after = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(red, after.frames[0].bitmap.?.at(0, 0).*);
    try testing.expect(before.frames[0].bitmap_id != after.frames[0].bitmap_id);
    try testing.expectEqualStrings("New", after.hit(.{}, .{}).region.name);
}

test "collisionmode clips polygon edges and closes the bottom and right outline" {
    const a = testing.allocator;
    const src = try sm.Bitmap.init(a, 16, 16);
    defer a.free(src.pixels);
    @memset(src.pixels, blue);
    const dst = try sm.Bitmap.init(a, 16, 16);
    defer a.free(dst.pixels);
    const meta: shell.Metadata = .{ .width = 16, .height = 16, .layout = .{ .base = &.{.{
        .name = "test",
        .id = 0,
        .shape = .{ .polygon = &.{
            .{ .x = std.math.minInt(i32), .y = 2 },
            .{ .x = 10, .y = 2 },
            .{ .x = 10, .y = 8 },
            .{ .x = std.math.minInt(i32), .y = 8 },
        } },
    }} } };
    try overlay.draw(a, dst, src, &meta, .{ .mode = .outline, .selecting = false, .rect = null });
    try testing.expect(!std.meta.eql(blue, dst.at(9, 5).*));
    try testing.expect(!std.meta.eql(blue, dst.at(3, 7).*));
    try testing.expectEqual(blue, dst.at(3, 6).*);
    var translated = meta;
    translated.layout.base_offset = .{ .x = 2, .y = 3 };
    try overlay.draw(a, dst, src, &translated, .{ .mode = .outline, .selecting = false, .rect = null });
    try testing.expect(!std.meta.eql(blue, dst.at(11, 8).*));
    try testing.expectEqual(blue, dst.at(9, 8).*);
}

test "collisionmode paints scaled outlines and optional names without changing the Shell hit mask" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try swatch(a, tmp.dir, "part.png", 80, 48, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\surface4
        \\{
        \\element0,overlay,part.png,-10,-5
        \\collision0,0,3,50,40,Head
        \\collisionex1,Eye,circle,61,14,5
        \\}
    });
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var scene: t.Scene = .{
        .actors = &.{.{ .surface = 4 }},
        .shell = try tmp.dir.realPathFileAlloc(io, ".", a),
        .balloon = "",
        .alpha = "full",
        .shell_scale = 150,
        .collision_mode = .outline,
    };
    const outlines = try renderer.draw(io, testing.allocator, a, scene);
    const bitmap = outlines.frames[0].bitmap.?;
    try testing.expect(bitmap.at(15, 12).a != 0 and bitmap.at(89, 66).a != 0);
    try testing.expectEqual(0, bitmap.at(14, 12).a);
    try testing.expectEqual(0, bitmap.at(34, 24).a);
    try testing.expectEqual(.empty, outlines.hit(.{}, .{ .x = 15, .y = 12 }).part);
    try testing.expectEqual(0, outlines.frames[0].input_bitmap.?.at(15, 12).a);
    try testing.expectEqual(0, bitmap.at(99, 21).a);
    try testing.expect(bitmap.at(99, 29).a != 0);
    const before = outlines.frames[0].bitmap_id;
    scene.collision_mode = .names;
    const names = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expect(before != names.frames[0].bitmap_id);
    const annotated = names.frames[0].bitmap.?;
    var ink = false;
    for (0..annotated.height) |y| for (17..88) |x| {
        if (y != 12 and y != 67 and annotated.at(@intCast(x), @intCast(y)).a != 0) ink = true;
    };
    try testing.expect(ink);
    scene.collision_mode = .off;
    const normal = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(0, normal.frames[0].bitmap.?.at(15, 12).a);
    try testing.expectEqual(null, normal.frames[0].input_bitmap);
    scene.actors = &.{.{ .surface = 4, .selection = .{ .epoch = 1, .shell = scene.shell, .revision = 0 } }};
    scene.collision_mode = .outline;
    const selecting = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(null, selecting.frames[0].input_bitmap);
    try testing.expect(selecting.frames[0].bitmap.?.at(14, 12).a != 0);

    // Ink mirrors with the Shell, but cannot turn the transparent contour
    // into an interactive region. Selection reuses the same projection.
    scene.actors = &.{.{ .surface = 4, .scaling = .{ .x = -10000, .y = -10000 } }};
    const mirrored = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expect(mirrored.frames[0].bitmap.?.at(104, 59).a != 0);
    try testing.expectEqual(0, mirrored.frames[0].bitmap.?.at(15, 12).a);
    try testing.expectEqual(.empty, mirrored.hit(.{}, .{ .x = 104, .y = 59 }).part);
    scene.collision_mode = .off;
    scene.actors = &.{.{
        .surface = 4,
        .scaling = .{ .x = -10000, .y = -10000 },
        .selection = .{ .epoch = 2, .shell = scene.shell, .revision = 0, .rect = .{ .left = 0, .top = 3, .right = 6, .bottom = 10 } },
    }};
    const selected = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(255, selected.frames[0].bitmap.?.at(104, 59).a);
    try testing.expectEqual(t.Point{ .x = 0, .y = 3 }, selected.hit(.{}, .{ .x = 104, .y = 59 }).selection.?.endpoint);
}

test "scene signed shell hits survive arena reset; a same-size surface swap updates pixels and collisions" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(path);
    try swatch(a, tmp.dir, "part.png", 3, 2, blue);
    try swatch(a, tmp.dir, "surface5.png", 1, 1, red);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\surface4
        \\{
        \\element0,overlay,part.png,-2,-1
        \\collision0,0,0,1,1,Head
        \\}
    });
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var actors = [_]t.Actor{.{ .surface = 4 }};
    var scene: t.Scene = .{ .actors = &actors, .shell = try a.dupe(u8, path), .balloon = "", .alpha = "full" };
    const first = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{ .x = -2, .y = -1 }, first.frames[0].origin);
    try testing.expectEqual(t.Point{ .x = -2, .y = -1 }, first.hit(.{}, .{}).point);
    try testing.expectEqual(3, first.frames[0].bitmap.?.width);
    try testing.expectEqual(2, first.frames[0].bitmap.?.height);
    try testing.expectEqual(blue, first.frames[0].bitmap.?.at(2, 1).*);
    _ = pool.reset(.free_all);
    scene.shell = path;
    try tmp.dir.deleteFile(io, "part.png");
    actors[0].alpha = 128;
    const cached = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(3, cached.frames[0].bitmap.?.width);
    try testing.expectEqual(2, cached.frames[0].bitmap.?.height);
    try testing.expectEqual(128, cached.frames[0].bitmap.?.at(2, 1).a);
    try testing.expectEqualStrings("Head", cached.hit(.{}, .{ .x = 2, .y = 1 }).region.name);
    actors[0].surface = 5;
    actors[0].alpha = 255;
    const swapped = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(3, swapped.frames[0].bitmap.?.width);
    try testing.expectEqual(2, swapped.frames[0].bitmap.?.height);
    try testing.expectEqual(red, swapped.frames[0].bitmap.?.at(2, 1).*);
    try testing.expectEqual(.empty, swapped.hit(.{}, .{}).part);
    try testing.expectEqual(t.Point{ .x = -2, .y = -1 }, swapped.local(.{}, .{}).?);
    try testing.expectEqualStrings("", swapped.hit(.{}, .{ .x = 2, .y = 1 }).region.name);
    actors[0].surface = 999;
    const retained = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(3, retained.frames[0].bitmap.?.width);
    try testing.expectEqual(2, retained.frames[0].bitmap.?.height);
    try testing.expectEqual(red, retained.frames[0].bitmap.?.at(2, 1).*);
    actors[0].surface = -1;
    const hidden = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(2, hidden.frames.len);
    try testing.expect(hidden.frames[0].bitmap == null and hidden.frames[1].bitmap == null);
    try testing.expectEqual(.empty, hidden.hit(.{}, .{ .x = 2, .y = 1 }).part);
    try testing.expectEqual(null, hidden.local(.{}, .{}));
}

test "script link palette applies choice ROPs to the background, keeps ink and restores balloon defaults" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = testing.io;
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data =
        \\use_self_alpha,1
        \\origin.x,4
        \\origin.y,4
        \\font.height,24
        \\font.bold,1
        \\cursor.blendmethod,none
        \\cursor.notselect.style,underline
        \\cursor.notselect.pen.color.g,77
        \\cursor.pen.color.r,19
        \\cursor.brush.color.g,58
        \\anchor.font.color.r,255
    });
    try swatch(a, tmp.dir, "balloons0.png", 175, 140, blue);
    var p = @import("player.zig").Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\f[cursornotselectstyle,square+underline]\\f[cursornotselectcolor,red]\\f[cursornotselectmethod,xorpen]" ++
        "\\f[cursornotselectpencolor,0,255,0]\\f[cursornotselectfontcolor,white]\\f[cursornotselectstyle,bogus]" ++
        "\\f[cursorstyle,square]\\f[cursorbrushcolor,#010203]\\f[cursorpencolor,lime]\\f[cursorfontcolor,default.anchor]\\f[cursormethod,copypen]" ++
        "\\f[cursorpencolor,default.plain]\\f[cursorbrushcolor,default.cursor]" ++
        "\\c\\q[HHH,a]\\n\\f[cursorstyle,underline]\\f[cursormethod,white]\\f[cursornotselectstyle,none]\\q[HHH,b]\\n" ++
        "\\f[cursorstyle,default]\\f[cursorcolor,default]\\f[cursorpencolor,default]\\f[cursormethod,default]\\q[HHH,c]\\n" ++
        "\\f[default]\\q[HHH,d]", false, 0);
    _ = try p.step(10000);
    const actors = try p.actors(a);
    const scene: t.Scene = .{ .shell = path, .balloon = path, .actors = actors };
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const normal = try renderer.draw(io, testing.allocator, a, scene);
    const first = normal.frames[1].bitmap.?;
    const cyan = sm.Pixel{ .r = 0, .g = 255, .b = 255, .a = 255 };
    const magenta = sm.Pixel{ .r = 255, .g = 0, .b = 255, .a = 255 };
    try testing.expectEqual(cyan, first.at(4, 4).*);
    try testing.expectEqual(magenta, first.at(5, 5).*);
    try testing.expectEqual(cyan, first.at(5, 28).*);
    for (first.pixels[5 * 175 .. 28 * 175]) |pixel| {
        if (std.meta.eql(pixel, sm.Pixel{ .r = 255, .g = 255, .b = 255, .a = 255 })) break;
    } else return error.MissingUnselectedInk;
    try testing.expectEqual(blue, first.at(4, 30).*);
    try testing.expectEqual(@as(u8, 77), first.at(5, 107).g);
    const point: t.Point = .{ .x = 5, .y = 5 };
    const id: t.WindowId = .{ .part = .balloon };
    try testing.expectEqual(0, normal.hit(id, point).label);
    actors[0].selected = normal.hit(id, point).label;
    const selected = try renderer.draw(io, testing.allocator, a, scene);
    const second = selected.frames[1].bitmap.?;
    try testing.expectEqual(0, selected.hit(id, point).label);
    try testing.expectEqual(@as(u8, 255), second.at(4, 4).g);
    try testing.expectEqual(sm.Pixel{ .r = 1, .g = 2, .b = 3, .a = 255 }, second.at(5, 5).*);
    for (second.pixels[5 * 175 .. 28 * 175]) |pixel| {
        if (std.meta.eql(pixel, red)) break;
    } else return error.MissingChoiceInk;
    actors[0].selected = 1;
    const underline = (try renderer.draw(io, testing.allocator, a, scene)).frames[1].bitmap.?;
    try testing.expectEqual(sm.Pixel{ .r = 0, .g = 255, .b = 0, .a = 255 }, underline.at(5, 55).*);
    actors[0].selected = 2;
    const restored = (try renderer.draw(io, testing.allocator, a, scene)).frames[1].bitmap.?;
    try testing.expectEqual(@as(u8, 19), restored.at(4, 56).r);
    try testing.expectEqual(@as(u8, 58), restored.at(5, 57).g);
}

test "script link palette keeps inherited brush inversion over text when only the frame changes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = testing.io;
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\norigin.x,4\norigin.y,4\nfont.height,24\nfont.bold,1\ncursor.blendmethod,not\n" });
    const white: sm.Pixel = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    const black: sm.Pixel = .{ .r = 0, .g = 0, .b = 0, .a = 255 };
    try swatch(a, tmp.dir, "balloons0.png", 160, 96, white);
    var p = @import("player.zig").Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\f[cursorpencolor,red]\\q[HHH,OnRead]\\n\\f[cursorstyle,square+underline]\\q[HHH,OnMore]", false, 0);
    _ = try p.step(10000);
    const actors = try p.actors(a);
    const scene: t.Scene = .{ .actors = actors, .shell = path, .balloon = path };
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var baseline: Renderer = .{};
    defer baseline.deinit(testing.allocator);
    const normal = try baseline.draw(io, testing.allocator, a, scene);
    for ([_]u32{ 4, 30 }, 0..) |y, index| {
        actors[0].selected = normal.hit(.{ .part = .balloon }, .{ .x = 5, .y = @intCast(y + 1) }).label;
        try testing.expectEqual(@as(u32, @intCast(index)), actors[0].selected);
        const hover = try renderer.draw(io, testing.allocator, a, scene);
        const dst = hover.frames[1].bitmap.?;
        try testing.expectEqual(black, dst.at(5, y + 1).*);
        // Check a real glyph pixel, not the white paper outside the label.
        for (y + 2..y + 22) |row| {
            for (6..48) |x| {
                if (!std.meta.eql(normal.frames[1].bitmap.?.at(@intCast(x), @intCast(row)).*, black)) continue;
                try testing.expectEqual(white, dst.at(@intCast(x), @intCast(row)).*);
                break;
            } else continue;
            break;
        } else return error.MissingChoiceInk;
    }
}

test "script link palette keeps text and artwork visible when a square inherits notmaskpen" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = testing.io;
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\norigin.x,4\norigin.y,4\nfont.height,24\nfont.bold,1\n" });
    try swatch(a, tmp.dir, "balloons0.png", 160, 96, blue);
    try swatch(a, tmp.dir, "button.png", 12, 12, red);
    var p = @import("player.zig").Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\f[cursornotselectstyle,square]\\q[HHH,OnRead]\\n\\__q[OnImage]\\_b[button.png,inline,--option=use_self_alpha]\\__q", false, 0);
    _ = try p.step(10000);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const view = try renderer.draw(io, testing.allocator, a, .{ .actors = try p.actors(a), .shell = path, .master = path, .balloon = path });
    const dst = view.frames[1].bitmap.?;
    const white: sm.Pixel = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    try testing.expectEqual(white, dst.at(4, 4).*);
    try testing.expectEqual(white, dst.at(5, 5).*);
    for (dst.pixels[5 * 160 .. 29 * 160]) |pixel| {
        if (std.meta.eql(pixel, sm.Pixel{ .r = 0, .g = 0, .b = 0, .a = 255 })) break;
    } else return error.MissingChoiceInk;
    try testing.expectEqual(white, dst.at(4, 30).*);
    try testing.expectEqual(red, dst.at(8, 34).*);
    try testing.expectEqual(1, view.hit(.{ .part = .balloon }, .{ .x = 8, .y = 34 }).label);
}

test "script link palette plain hover without a square keeps ink distinct from paper" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = testing.io;
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    var p = @import("player.zig").Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\f[height,24]\\f[bold,true]\\f[cursorstyle,underline]\\q[HHH,OnRead]\\n" ++
        "\\f[anchorstyle,none]\\_a[OnLink]HHH\\_a\\n\\f[cursorfontcolor,red]\\q[HHH,OnNext]", false, 0);
    _ = try p.step(10000);
    const actors = try p.actors(a);
    const scene: t.Scene = .{ .actors = actors, .shell = path, .balloon = "" };
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var baseline: Renderer = .{};
    defer baseline.deinit(testing.allocator);
    const normal = try baseline.draw(io, testing.allocator, a, scene);
    const paper = normal.frames[1].bitmap.?.at(14, 14).*;
    const id: t.WindowId = .{ .part = .balloon };
    for (0..3) |index| {
        const y: u32 = @intCast(14 + 26 * index);
        const point: t.Point = .{ .x = 15, .y = @intCast(y + 1) };
        actors[0].selected = normal.hit(id, point).label;
        try testing.expectEqual(@as(u32, @intCast(index)), actors[0].selected);
        const hover = try renderer.draw(io, testing.allocator, a, scene);
        const dst = hover.frames[1].bitmap.?;
        try testing.expectEqual(paper, dst.at(14, y).*);
        try testing.expectEqual(index == 1, std.meta.eql(paper, dst.at(15, y + 25).*));
        // Exclude the underline: it must not be the only visible part.
        for (y + 2..y + 22) |row| {
            for (dst.pixels[row * dst.width + 16 .. row * dst.width + 50]) |pixel| {
                if (if (index == 2) std.meta.eql(pixel, red) else !std.meta.eql(pixel, paper)) break;
            } else continue;
            break;
        } else return error.MissingHoverInk;
    }
}

test "script link palette vertical hit targets cover wide glyphs and narrow marker cells" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var page = try balloon.plain(a, 0, .{});
    page.geometry.vertical = true;
    // The same 10px column contains advances wider and narrower than one cell.
    var runs = [_]balloon.model.Run{
        .{ .label = 0, .text = "W", .bounds = .{ .left = 18, .right = 32, .top = 20, .bottom = 28 } },
        .{ .label = 1, .text = "i", .bounds = .{ .left = 23, .right = 27, .top = 28, .bottom = 36 } },
    };
    page.page.runs = &runs;
    const dst = page.canvas.bitmap;
    const frame: t.Frame = .{ .id = .{ .part = .balloon }, .bitmap = dst };
    const actor: t.Actor = .{ .links = &.{ .{ .label = "W", .id = "wide" }, .{ .label = "i", .id = "thin" } } };
    const map: HitMap = .{ .balloon_width = dst.width, .balloon_height = dst.height, .targets = try Target.collect(a, &page, &actor) };
    for ([_]i32{ 18, 31 }) |x| try testing.expectEqual(0, map.hit(&frame, .{ .x = x, .y = 25 }, false).label);
    for ([_]i32{ 20, 29 }) |x| try testing.expectEqual(1, map.hit(&frame, .{ .x = x, .y = 35 }, false).label);
    try testing.expectEqual(null, map.hit(&frame, .{ .x = 32, .y = 25 }, false).label);
    try testing.expectEqual(null, map.hit(&frame, .{ .x = 30, .y = 35 }, false).label);
}

test "script link palette vertical underline belongs to the clickable cell, not just narrow ink" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = testing.io;
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\norigin.x,70\norigin.y,8\nvertical,1\nfont.height,16\n" });
    try swatch(a, tmp.dir, "balloons0.png", 100, 80, blue);
    var p = @import("player.zig").Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\f[cursornotselectstyle,underline]\\f[cursornotselectpencolor,red]\\q[i,OnVertical]", false, 0);
    _ = try p.step(10000);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const view = try renderer.draw(io, testing.allocator, a, .{ .actors = try p.actors(a), .shell = path, .balloon = path });
    try testing.expectEqual(red, view.frames[1].bitmap.?.at(69, 12).*);
    try testing.expectEqual(0, view.hit(.{ .part = .balloon }, .{ .x = 69, .y = 12 }).label);
    try testing.expectEqual(null, view.hit(.{ .part = .balloon }, .{ .x = 70, .y = 12 }).label);
}

test "script link palette draws the marker around an image without erasing the button" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\norigin.x,4\norigin.y,4\n" });
    try swatch(a, tmp.dir, "balloons0.png", 100, 80, blue);
    try swatch(a, tmp.dir, "button.png", 12, 12, red);
    var p = @import("player.zig").Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\f[cursornotselectstyle,square]\\f[cursornotselectpencolor,lime]\\f[cursornotselectmethod,copypen]" ++
        "\\f[cursorstyle,none]\\__q[OnImage]\\_b[button.png,inline,--option=use_self_alpha]\\__q", false, 0);
    _ = try p.step(10000);
    const actors = try p.actors(a);
    const scene: t.Scene = .{ .actors = actors, .shell = path, .master = path, .balloon = path };
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const normal = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(sm.Pixel{ .r = 0, .g = 255, .b = 0, .a = 255 }, normal.frames[1].bitmap.?.at(4, 4).*);
    try testing.expectEqual(red, normal.frames[1].bitmap.?.at(8, 8).*);
    actors[0].selected = normal.hit(.{ .part = .balloon }, .{ .x = 8, .y = 8 }).label;
    const hover = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(red, hover.frames[1].bitmap.?.at(4, 4).*);
}

test "inline PNG data in a frozen script wraps, layers and remains clickable until balloon repaint unlocks" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\norigin.x,4\norigin.y,4\nwordwrappoint.x,24\n" });
    try swatch(a, tmp.dir, "balloons0.png", 100, 80, blue);
    const png = "\"data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAEUlEQVR4nGPg5GBn+M/AUA8ABS4BlzMl2n4AAAAASUVORK5CYII=\"";
    // UKADOC's 16x14 RGB example; opaque must preserve its white top-left pixel.
    const example =
        \\\_b["data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAABAAAAAOCAIAAACpTQvdAAAAl0lEQVR42oVSCQ7AIAiDl6MvZyCMQ122JQSh5agiM0P/JmL4dGQxCIEjruSd6QRBE7D86nRCibMTTvScQPTazsEBfgaECUoQHAyfzXytLbMtTutQOdZhQ2uHc4dNlssOTrBWr40q2tNsXTq186myikUCsJYuU1bV81g2TJUs7bm8WC8fmKtKXC4O/1XaCVeVYmL6eIsRfwDNfLdu1l4zPAAAAABJRU5ErkJggg==",inline,opaque]
    ;
    const script = "\\b[6]\\_b[\"data:image/png;base64,!!!!\",inline]" ++
        "\\__q[top]\\_b[" ++ png ++ ",6,6,--clipping=1 0 2 1,--scaling=8 8,--option=foreground,--option=fixed]\\__q" ++
        "\\__q[first]" ++ example ++ "\\__q" ++
        "\\__q[second]\\_b[" ++ png ++ ",inline,--clipping=1 0 2 1,--scaling=16 16]\\__q";
    var player = @import("player.zig").Player.init(testing.allocator, 0, null);
    defer player.deinit();
    try player.start(script, false, 0);
    _ = try player.step(0);
    const actors = try player.actors(a);
    var data: @import("relay.zig").Snapshot = .{
        .memory = .init(testing.allocator),
        .generation = 1,
        .shell = .{ .name = "", .path = path },
        .balloon = .{ .name = "", .path = path },
        .scene = .{ .actors = actors, .shell = path, .balloon = path },
    };
    defer data.memory.deinit();
    try data.freeze(actors);
    try player.start("\\![lock,balloonrepaint,manual]", false, 1);
    _ = try player.step(1);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const shown = try renderer.draw(io, testing.allocator, a, data.scene);
    const id = t.WindowId{ .part = .balloon };
    try testing.expectEqual(2, shown.sizes[0].lines);
    try testing.expectEqual(sm.Pixel{ .r = 255, .g = 255, .b = 255, .a = 255 }, shown.frames[1].bitmap.?.at(4, 4).*);
    try testing.expectEqual(red, shown.frames[1].bitmap.?.at(6, 6).*);
    try testing.expectEqual(0, shown.hit(id, .{ .x = 6, .y = 6 }).label);
    try testing.expectEqual(1, shown.hit(id, .{ .x = 17, .y = 6 }).label);
    try testing.expectEqual(2, shown.hit(id, .{ .x = 6, .y = 21 }).label);

    data.scene.actors = try player.actors(a);
    data.scene.balloon_locked = player.balloon_lock != .unlocked;
    const held = try renderer.draw(io, testing.allocator, a, data.scene);
    try testing.expectEqual(red, held.frames[1].bitmap.?.at(6, 21).*);
    try testing.expectEqual(2, held.hit(id, .{ .x = 6, .y = 21 }).label);
    try player.start("\\![unlock,balloonrepaint]", false, 2);
    _ = try player.step(2);
    try player.start(script, true, 3);
    _ = try player.step(3);
    data.scene.actors = try player.actors(a);
    data.scene.balloon_locked = player.balloon_lock != .unlocked;
    const released = try renderer.draw(io, testing.allocator, a, data.scene);
    try testing.expect(released.frames[1].bitmap == null);
}

test "scene paints image-only choices from the Ghost master and hits the top layer at display scale" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\norigin.x,4\norigin.y,4\n" });
    try swatch(a, tmp.dir, "surface0.png", 12, 12, blue);
    try swatch(a, tmp.dir, "balloons0.png", 100, 80, blue);
    const master = try tmp.dir.createDirPathOpen(io, "ghost/master", .{});
    defer master.close(io);
    try swatch(a, master, "button.png", 6, 4, red);
    try swatch(a, master, "back.png", 20, 8, blue);
    const center = t.Cursor{ .x = .{ .unit = .center }, .y = .{ .unit = .center } };
    const actors = [_]t.Actor{.{
        .text = "\u{fffc}\u{fffc}\u{fffc}",
        .spans = &.{
            .{ .start = 0, .end = 3, .label = 0, .layout = .{ .picture = .{ .path = "missing.png" } } },
            .{ .start = 3, .end = 6, .label = 1, .layout = .{ .picture = .{ .path = "button.png", .at = center, .alpha = .self, .scaling = "200% 200%", .foreground = true } } },
            .{ .start = 6, .end = 9, .label = 2, .layout = .{ .picture = .{ .path = "back.png", .at = center, .alpha = .self } } },
        },
        .links = &.{ .{ .id = "missing", .label = "" }, .{ .id = "button", .label = "" }, .{ .id = "back", .label = "" } },
    }};
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const view = try renderer.draw(io, testing.allocator, a, .{
        .actors = &actors,
        .shell = path,
        .master = try master.realPathFileAlloc(io, ".", a),
        .balloon = path,
        .balloon_scale = 150,
    });
    const id = t.WindowId{ .part = .balloon };
    try testing.expectEqual(red, view.frames[1].bitmap.?.at(75, 60).*);
    try testing.expectEqual(1, view.hit(id, .{ .x = 66, .y = 54 }).label);
    try testing.expectEqual(1, view.hit(id, .{ .x = 83, .y = 65 }).label);
    try testing.expectEqual(2, view.hit(id, .{ .x = 84, .y = 60 }).label);
    try testing.expectEqual(null, view.hit(id, .{ .x = 75, .y = 66 }).label);
}

test "appearance mirrors rendered pixels and hit coordinates on independent relative axes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const bitmap = try sm.Bitmap.init(a, 4, 2);
    @memset(bitmap.pixels, blue);
    bitmap.at(3, 0).* = red;
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0.png", .data = try image.encode(a, bitmap) });
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var actors = [_]t.Actor{.{ .scaling = .{ .x = -5000, .y = 15000 } }};
    const scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = path, .alpha = "full", .shell_scale = 200 };
    const view = try renderer.draw(io, testing.allocator, a, scene);
    const scaled_bitmap = view.frames[0].bitmap.?;
    try testing.expectEqual(4, scaled_bitmap.width);
    try testing.expectEqual(6, scaled_bitmap.height);
    try testing.expectEqual(red, scaled_bitmap.at(0, 0).*);
    try testing.expectEqual(t.Point{ .x = 3, .y = 0 }, view.hit(.{}, .{}).point);
    actors[0].scaling = .{ .x = 5000, .y = -15000 };
    const flipped = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(red, flipped.frames[0].bitmap.?.at(3, 5).*);
    try testing.expectEqual(t.Point{ .x = 3, .y = 0 }, flipped.hit(.{}, .{ .x = 3, .y = 5 }).point);
    try testing.expectEqual(t.Point{ .x = -1, .y = 2 }, flipped.local(.{}, .{ .x = -1, .y = -1 }).?);
}

test "script typography skips unsafe font files and preserves family priority and Balloon fallback" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\nfont.name,serif\nfont.height,23\n" });
    try swatch(a, tmp.dir, "balloons0.png", 300, 100, blue);
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.ttf", .data = "broken" });
    var p = @import("player.zig").Player.init(testing.allocator, 0, null);
    defer p.deinit();
    const scene: t.Scene = .{ .actors = &.{}, .shell = "", .balloon = path, .master = path };
    const plain = try renderSpeech(io, a, &scene, &.{ .text = "iiiWWW" }, .{});
    try p.start(
        \\\_q\f[name,../bad.otf,broken.ttf,YASSPAbsentFamily]iiiWWW
    , false, 0);
    try testing.expect((try p.step(0)).? == .finished);
    const actor = (try p.actors(a))[0];
    const fallback = try renderSpeech(io, a, &scene, &actor, .{});
    try testing.expectEqualSlices(sm.Pixel, plain.canvas.bitmap.pixels, fallback.canvas.bitmap.pixels);
    try p.start(
        \\\_q\f[name,YASSPAbsentFamily,monospace,serif]iiiWWW
    , false, 0);
    try testing.expect((try p.step(0)).? == .finished);
    const ordered = try renderSpeech(io, a, &scene, &(try p.actors(a))[0], .{});
    const mono = try balloon.render(io, a, path, 0, .{ .text = "iiiWWW", .font = "monospace" });
    try testing.expectEqualSlices(sm.Pixel, mono.canvas.bitmap.pixels, ordered.canvas.bitmap.pixels);
}

test "script typography moves painted choice and hit target together during a wait without adding glyphs" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var p = @import("player.zig").Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start(
        \\\_q\q[Click,OnClick]\_w[100]\f[align,right]\_w[100]
    , false, 0);
    var views: [2]HitMap = undefined;
    var frames: [2]t.Frame = undefined;
    for (0..2) |i| {
        const before = p.revision;
        try testing.expect(try p.step(i * 100) == null);
        try testing.expect(before != p.revision);
        const actors = try p.actors(a);
        const scene: t.Scene = .{ .actors = actors, .shell = "", .balloon = "" };
        const result = renderSpeech(testing.io, a, &scene, &actors[0], .{}) catch |err| switch (@as(anyerror, err)) {
            error.FileNotFound => return error.SkipZigTest,
            else => return err,
        };
        const bitmap = result.canvas.bitmap;
        views[i] = .{ .targets = try Target.collect(a, &result, &actors[0]), .balloon_width = bitmap.width, .balloon_height = bitmap.height };
        frames[i] = .{ .id = .{ .part = .balloon }, .bitmap = bitmap };
        const x = if (i == 0) result.geometry.origin.x else result.geometry.wrap - 1;
        const y = result.geometry.origin.y + 17;
        try testing.expectEqual(0, views[i].hit(&frames[i], .{ .x = x, .y = y }, false).label);
        const pixel = bitmap.at(@intCast(x), @intCast(y));
        try testing.expectEqual(156, pixel.b);
    }
    const old = views[0].targets[0].bounds;
    try testing.expectEqual(null, views[1].hit(&frames[1], .{ .x = old.left, .y = old.top }, false).label);
    try testing.expectEqualStrings("Click", p.link(0, 0).?.label);
}

test "prompt completion fits beside the caret without scrolling the typed draft away" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\ncommunicatebox.width,96\ncommunicatebox.height,18\n" });
    try swatch(a, tmp.dir, "balloonc3.png", 140, 52, blue);
    var prompt: @import("prompt.zig").Prompt = .{};
    defer prompt.deinit(testing.allocator);
    try prompt.open(testing.allocator, .{ .kind = .input, .value = "alias", .args = &.{ "open", "inputbox", "alias", "--text=a" } }, 0, .{});
    var actor: t.Actor = .{};
    try prompt.appendEditor(a, &actor);
    const scene: t.Scene = .{ .actors = (&actor)[0..1], .shell = "", .balloon = path };
    const original = try renderSpeech(io, a, &scene, &actor, .{});
    const sky: [120][3]u8 = @splat("空".*);
    const long = "a" ++ std.mem.asBytes(&sky);
    try prompt.setCompletions(testing.allocator, long);
    actor = .{};
    try prompt.appendEditor(a, &actor);
    const preview = try renderSpeech(io, a, &scene, &actor, .{});
    try testing.expectEqualStrings("a|", preview.page.runs[0].text);
    try testing.expectEqual(0, preview.page.first);
    try testing.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(original.canvas.bitmap.pixels), std.mem.sliceAsBytes(preview.canvas.bitmap.pixels)));
    _ = try prompt.handle(testing.allocator, a, .{ .kind = .key, .vk = 9 }, 1);
    const submitted = (try prompt.handle(testing.allocator, a, .{ .kind = .key, .vk = 13 }, 2)).?;
    try testing.expectEqualStrings(long, submitted.refs[1].?);
}

test "slider skin keeps its cancel button and choices separate from the moving thumb" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\norigin.x,5\norigin.y,5\ncommunicatebox.width,96\n" });
    try swatch(a, tmp.dir, "balloonc3.png", 180, 60, red);
    try swatch(a, tmp.dir, "balloons0.png", 180, 90, blue);
    try swatch(a, tmp.dir, "cancel_up.png", 12, 12, blue);
    var prompt: @import("prompt.zig").Prompt = .{};
    defer prompt.deinit(testing.allocator);
    try prompt.open(testing.allocator, .{ .kind = .input, .value = "size", .args = &.{ "open", "sliderinput", "size", "", "-4", "-4", "4" } }, 0, .{});
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const window = t.WindowId{ .part = .balloon };
    var first: ?sm.Pixel = null;
    for (0..2) |i| {
        var actor = t.Actor{ .text = "Skip", .spans = &.{.{ .start = 0, .end = 4, .label = 0 }}, .links = &.{.{ .id = "OnSkip", .label = "Skip" }} };
        try prompt.appendEditor(a, &actor);
        const view = try renderer.draw(io, testing.allocator, a, .{ .actors = (&actor)[0..1], .shell = path, .balloon = path });
        const link = view.hits[0].targets[0].bounds;
        try testing.expectEqual(0, view.hit(window, .{ .x = link.left, .y = link.top }).label);
        try testing.expectEqual(.cancel, view.hit(window, .{ .x = 108, .y = 34 }).editor);
        const rail = view.hit(window, .{ .x = 10, .y = 74 });
        try testing.expectEqual(prompt.serial, rail.editor_serial);
        const pixel = view.frames[1].bitmap.?.at(10, 68).*;
        if (i == 0) {
            first = pixel;
            _ = try prompt.handle(testing.allocator, a, .{ .kind = .key, .vk = 35 }, 1);
        } else try testing.expect(!std.meta.eql(first.?, pixel));
    }
}

test "Balloon standalone editor paints scoped captions and advances online frames with and without a slider" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data =
        \\use_self_alpha,full
        \\overlay_outside_balloon,1
        \\onlinemarker.x,--4
        \\onlinemarker.y,5
        \\onlinemarker.interval,60
        \\sstpmarker.x,8
        \\sstpmarker.y,5
        \\sstpmessage.x,24
        \\sstpmessage.y,1
        \\number.x,192
        \\number.y,1
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloonc5s.txt", .data = "communicatebox.y,28\ncommunicatebox.height,48\nonlinemarker.filename,busy\nonlinemarker.interval,80\n" });
    for (0..6) |skin| try swatch(a, tmp.dir, try a.print("balloonc{d}.png", .{skin}), 200, 84, blue);
    try swatch(a, tmp.dir, "balloonk0.png", 200, 84, blue);
    try swatch(a, tmp.dir, "sstpk.png", 4, 4, red);
    try swatch(a, tmp.dir, "cancel_up.png", 12, 12, red);
    const green: sm.Pixel = .{ .r = 0, .g = 255, .b = 0, .a = 255 };
    try swatch(a, tmp.dir, "onlinek0.png", 6, 4, red);
    try swatch(a, tmp.dir, "onlinek1.png", 6, 4, green);
    try swatch(a, tmp.dir, "busy0.png", 6, 4, green);
    try swatch(a, tmp.dir, "busy1.png", 6, 4, red);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var actor: t.Actor = .{
        .scope = 1,
        .surface = -1,
        .text = "|",
        .online = true,
        .balloon_sender = "Mail",
        .balloon_number = "1/5",
        .editor = .{ .serial = 1, .skin = 0, .position = .{}, .dialogue_end = 0, .completion_start = 0, .field_start = 0, .placeholder = false },
    };
    var scene: t.Scene = .{ .actors = (&actor)[0..1], .shell = path, .balloon = path, .now_ms = 100 };
    const editor = &actor.editor.?;
    for (0..6) |skin| {
        editor.skin = @intCast(skin);
        editor.multiline = skin == 5;
        const view = try renderer.draw(io, testing.allocator, a, scene);
        const bitmap = view.frames[1].bitmap.?;
        try testing.expectEqual(@as(u64, if (skin == 5) 180 else 160), view.next_online);
        try testing.expectEqual(if (skin == 5) green else red, bitmap.at(0, 5).*);
        try testing.expectEqual(red, bitmap.at(12, 5).*);
        // Neither the editor fill nor either icon reaches these two caption bands.
        for ([_]u32{ 28, 140 }) |start| {
            for (0..20) |row| {
                const offset = row * bitmap.width + start;
                for (bitmap.pixels[offset..][0..56]) |pixel| {
                    if (!std.meta.eql(pixel, blue)) break;
                } else continue;
                break;
            } else return error.MissingEditorCaption;
        }
    }
    scene.now_ms = 185;
    const textarea = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(260, textarea.next_online);
    try testing.expectEqual(red, textarea.frames[1].bitmap.?.at(0, 5).*);
    editor.skin = 3;
    editor.multiline = false;
    editor.slider = .{ .range = .{}, .value = 5 };
    const slider = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(220, slider.next_online);
    try testing.expectEqual(green, slider.frames[1].bitmap.?.at(0, 5).*);
    try testing.expectEqual(.cancel, slider.hit(.{ .scope = 1, .part = .balloon }, .{ .x = 202, .y = 35 }).editor);

    actor.text = "?|";
    editor.dialogue_end = 1;
    editor.completion_start = 1;
    editor.field_start = 1;
    const stack = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(220, stack.next_online);
    const stacked = stack.frames[1].bitmap.?;
    try testing.expectEqual(blue, stacked.at(0, 5).*);
    try testing.expectEqual(blue, stacked.at(8, 5).*);
    try testing.expectEqual(green, stacked.at(0, 84 + balloon.slider.height + 5).*);
    try testing.expectEqual(red, stacked.at(12, 84 + balloon.slider.height + 5).*);
}

test "Balloon stacked editor predicts the opposite side's offset, containment and combined dimensions" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,full\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloons1s.txt", .data = "windowposition.x,30\nwindowposition.limit,0\n" });
    try swatch(a, tmp.dir, "surface0.png", 80, 6, red);
    try swatch(a, tmp.dir, "balloons0.png", 350, 64, red);
    try swatch(a, tmp.dir, "balloons1.png", 350, 80, blue);
    try swatch(a, tmp.dir, "balloonc3.png", 180, 60, blue);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var actor: t.Actor = .{ .text = "?|", .editor = .{
        .serial = 1,
        .skin = 3,
        .position = .{},
        .dialogue_end = 1,
        .completion_start = 1,
        .field_start = 1,
        .placeholder = false,
        .slider = .{ .range = .{}, .value = 0 },
    } };
    const scene: t.Scene = .{ .actors = (&actor)[0..1], .shell = path, .balloon = path, .alpha = "full" };
    const left = (try renderer.draw(io, testing.allocator, a, scene)).frames[1];
    try testing.expectEqual(t.Point{ .x = -350 }, left.origin);
    try testing.expectEqual(t.Point{ .x = 110 }, left.alternate.?);
    try testing.expectEqual(false, left.alternate_limit);
    try testing.expectEqual(t.Point{ .x = 350, .y = 60 + balloon.slider.height + 80 }, left.alternate_size.?);
    actor.balloon_right = true;
    const right = (try renderer.draw(io, testing.allocator, a, scene)).frames[1];
    try testing.expectEqual(t.Point{ .x = 110 }, right.origin);
    try testing.expectEqual(t.Point{ .x = -350 }, right.alternate.?);
    try testing.expectEqual(true, right.alternate_limit);
    try testing.expectEqual(t.Point{ .x = 350, .y = 60 + balloon.slider.height + 64 }, right.alternate_size.?);

    // Without c5, both halves use the selected side of the dialogue pair.
    actor.editor.?.skin = 5;
    actor.editor.?.multiline = true;
    actor.editor.?.slider = null;
    const fallback = (try renderer.draw(io, testing.allocator, a, scene)).frames[1];
    try testing.expectEqual(160, fallback.bitmap.?.height);
    try testing.expectEqual(t.Point{ .x = 350, .y = 128 }, fallback.alternate_size.?);
}

test "Balloon stacked editor compares undecorated sides but hits both overflowing layers" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data =
        \\use_self_alpha,full
        \\overlay_outside_balloon,1
        \\onlinemarker.x,--40
        \\onlinemarker.y,--8
        \\arrow0.x,--12
        \\arrow0.y,--6
        \\origin.x,8
        \\origin.y,8
    });
    try swatch(a, tmp.dir, "surface0.png", 80, 6, red);
    try swatch(a, tmp.dir, "balloons0.png", 350, 80, blue);
    try swatch(a, tmp.dir, "balloons1.png", 350, 80, blue);
    try swatch(a, tmp.dir, "balloonc5.png", 180, 62, blue);
    try swatch(a, tmp.dir, "online0.png", 10, 8, red);
    try swatch(a, tmp.dir, "arrow0.png", 10, 10, red);
    try swatch(a, tmp.dir, "ok_up.png", 12, 12, red);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var actor: t.Actor = .{
        .online = true,
        .text = "Go1\n2\n3\n4\n5|",
        .links = &.{.{ .id = "go", .label = "Go" }},
        .spans = &.{.{ .start = 0, .end = 2, .label = 0 }},
        .editor = .{ .serial = 8, .skin = 5, .multiline = true, .position = .{}, .dialogue_end = 2, .completion_start = 2, .field_start = 2, .placeholder = false },
    };
    const scene: t.Scene = .{ .actors = (&actor)[0..1], .shell = path, .balloon = path, .alpha = "full" };
    const id: t.WindowId = .{ .part = .balloon };
    for ([_]bool{ false, true }) |right| {
        actor.balloon_right = right;
        const view = try renderer.draw(io, testing.allocator, a, scene);
        const frame = view.frames[1];
        const body = frame.balloon_body.?;
        try testing.expectEqual(390, frame.bitmap.?.width);
        try testing.expectEqual(156, frame.bitmap.?.height);
        try testing.expectEqual(350, body.w);
        try testing.expectEqual(142, body.h);
        try testing.expectEqual(@as(i32, if (right) 80 else -350), frame.origin.x + body.x);
        try testing.expectEqual(@as(i32, if (right) -350 else 80), frame.alternate.?.x);
        try testing.expectEqual(t.Point{ .x = 350, .y = 142 }, frame.alternate_size.?);
        try testing.expectEqual(.up, view.hit(id, .{ .x = 3, .y = 3 }).scroll_arrow.?);
        try testing.expectEqual(.ok, view.hit(id, .{ .x = 176, .y = 52 }).editor);
        try testing.expectEqual(red, frame.bitmap.?.at(3, 71).*);
        try testing.expectEqual(0, view.hit(id, .{ .x = 49, .y = 85 }).label);
    }
}

test "Balloon stacked editor keeps package DPI when only the question needs built-in artwork" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,full\ndpi,192\nonlinemarker.x,0\nonlinemarker.y,0\nonlinemarker.interval,120\n" });
    try swatch(a, tmp.dir, "balloonc5.png", 360, 64, blue);
    try swatch(a, tmp.dir, "online0.png", 6, 6, red);
    try swatch(a, tmp.dir, "online1.png", 6, 6, blue);
    try swatch(a, tmp.dir, "cancel_up.png", 12, 12, red);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const actor: t.Actor = .{ .surface = -1, .online = true, .text = "?|", .editor = .{
        .serial = 1,
        .skin = 5,
        .multiline = true,
        .position = .{},
        .dialogue_end = 1,
        .completion_start = 1,
        .field_start = 1,
        .placeholder = false,
    } };
    const view = try renderer.draw(io, testing.allocator, a, .{ .actors = (&actor)[0..1], .shell = path, .balloon = path, .display_dpi = 96 });
    try testing.expectEqual(180, view.frames[1].bitmap.?.width);
    try testing.expectEqual(.cancel, view.hit(.{ .part = .balloon }, .{ .x = 173, .y = 25 }).editor);
    try testing.expectEqual(120, view.next_online);
    try testing.expectEqual(red, view.frames[1].bitmap.?.at(1, 1).*);
}

test "Balloon textarea keeps overflowing draft arrows and stacked OK aligned independently of the question" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,full\noverlay_outside_balloon,1\narrow0.x,--14\narrow0.y,5\narrow1.x,1\narrow1.y,26\n" });
    try swatch(a, tmp.dir, "balloons0.png", 148, 90, blue);
    try swatch(a, tmp.dir, "balloonc5.png", 120, 62, blue);
    try swatch(a, tmp.dir, "ok_up.png", 12, 12, red);
    try swatch(a, tmp.dir, "cancel_up.png", 12, 12, blue);
    try swatch(a, tmp.dir, "arrow0.png", 10, 10, red);
    try swatch(a, tmp.dir, "arrow1.png", 8, 8, red);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var actor = t.Actor{ .surface = -1, .text = "?1\n2\n3\n4\n5|", .editor = .{
        .serial = 8,
        .skin = 5,
        .multiline = true,
        .position = .{},
        .dialogue_end = 1,
        .completion_start = 1,
        .field_start = 1,
        .placeholder = false,
    } };
    const scene = t.Scene{ .actors = (&actor)[0..1], .shell = path, .balloon = path };
    const id: t.WindowId = .{ .part = .balloon };
    const end = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expect(end.sizes[0].editor_page.?.first > 0);
    try testing.expectEqual(.up, end.hit(id, .{ .x = 3, .y = 8 }).scroll_arrow.?);
    try testing.expectEqual(8, end.hit(id, .{ .x = 3, .y = 8 }).editor_serial);
    try testing.expectEqual(red, end.frames[1].bitmap.?.at(106, 48).*);
    try testing.expectEqual(.ok, end.hit(id, .{ .x = 106, .y = 48 }).editor);
    actor.editor.?.scroll = 0;
    const top = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(0, top.sizes[0].editor_page.?.first);
    try testing.expectEqual(.down, top.hit(id, .{ .x = 3, .y = 29 }).scroll_arrow.?);
    try testing.expectEqual(.ok, top.hit(id, .{ .x = 92, .y = 48 }).editor);
}

test "prompt skin uses balloonc artwork, button hits, c0 fallback and keeps dialogue links" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\norigin.x,5\norigin.y,5\ncommunicatebox.width,96\n" });
    try swatch(a, tmp.dir, "surface0.png", 5, 4, blue);
    try swatch(a, tmp.dir, "balloons0.png", 132, 90, blue);
    try swatch(a, tmp.dir, "balloonc0.png", 130, 50, blue);
    try swatch(a, tmp.dir, "balloonc7.png", 144, 60, red);
    try swatch(a, tmp.dir, "cancel_up.png", 12, 12, blue);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var prompt: @import("prompt.zig").Prompt = .{};
    defer prompt.deinit(testing.allocator);
    try prompt.open(testing.allocator, .{ .kind = .input, .value = "entry", .args = &.{ "open", "inputbox", "entry", "--balloon=7" } }, 0, .{});
    var actor = t.Actor{ .text = "Skip", .spans = &.{.{ .start = 0, .end = 4, .label = 0 }}, .links = &.{.{ .id = "OnSkip", .label = "Skip" }} };
    try prompt.appendEditor(a, &actor);
    const scene: t.Scene = .{ .actors = (&actor)[0..1], .shell = path, .balloon = path };
    const view = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(red, view.frames[1].bitmap.?.at(0, 0).*);
    const cancel = view.hit(.{ .part = .balloon }, .{ .x = 108, .y = 34 });
    try testing.expectEqual(.cancel, cancel.editor);
    try testing.expectEqual(prompt.serial, cancel.editor_serial);
    const hit = view.hits[0].targets[0].bounds;
    try testing.expect(hit.top >= 60);
    try testing.expectEqual(0, view.hit(.{ .part = .balloon }, .{ .x = hit.left, .y = hit.top }).label);
    var locked = scene;
    locked.balloon_locked = true;
    locked.actors = &.{.{}};
    const held = try renderer.draw(io, testing.allocator, a, locked);
    const frozen = held.hit(.{ .part = .balloon }, .{ .x = 108, .y = 34 });
    try testing.expectEqual(.cancel, frozen.editor);
    try testing.expectEqual(prompt.serial, frozen.editor_serial);
    actor.editor.?.skin = 3;
    const fallback = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(blue, fallback.frames[1].bitmap.?.at(0, 0).*);
    try testing.expectEqual(140, fallback.frames[1].bitmap.?.height);
    // A pack consisting only of input art still needs a usable question.
    try tmp.dir.deleteFile(io, "balloons0.png");
    const standalone = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expect(standalone.hits[0].targets[0].bounds.top >= 50);
    try tmp.dir.deleteFile(io, "balloonc0.png");
    const plain = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expect(plain.frames[1].bitmap != null and plain.hits[0].targets[0].label == 0);
}

test "scene routes local hits to the requested scaled window and only visible inline text" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\norigin.x,5\norigin.y,5\nvalidrect.bottom,16\nfont.height,18\n" });
    try swatch(a, tmp.dir, "surface0.png", 3, 4, blue);
    try swatch(a, tmp.dir, "surface10.png", 2, 2, red);
    try swatch(a, tmp.dir, "balloons0.png", 96, 64, blue);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var actors = [_]t.Actor{ .{ .scope = 1, .surface = 10 }, .{ .balloon = 6 } };
    const scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = path, .alpha = "full", .shell_scale = 200, .balloon_scale = 150 };
    const initial = try renderer.draw(io, testing.allocator, a, scene);
    const dialogue: t.WindowId = .{ .part = .balloon };
    try testing.expectEqual(4, initial.frames.len);
    try testing.expectEqual(6, initial.frames[0].bitmap.?.width);
    try testing.expectEqual(.empty, initial.hit(dialogue, .{}).part);
    try testing.expectEqual(1, initial.hit(.{ .scope = 1 }, .{}).scope);
    try testing.expectEqual(.empty, initial.hit(.{ .scope = 2 }, .{}).part);
    try testing.expectEqual(null, initial.local(.{ .scope = 2 }, .{}));
    try testing.expectEqual(t.Point{ .x = 40, .y = -9 }, initial.local(.{}, .{ .x = 80, .y = -18 }).?);
    actors[1].wait = true;
    actors[1].text = "old\nGo";
    actors[1].links = &.{ .{ .id = "old", .label = "old" }, .{ .id = "go", .label = "Go", .anchor = true } };
    actors[1].spans = &.{ .{ .start = 0, .end = 3, .label = 0 }, .{ .start = 4, .end = 6, .label = 1 } };
    const view = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(2, view.sizes.len);
    try testing.expectEqual(96, view.frames[1].bitmap.?.height);
    try testing.expectEqual(-144, view.frames[1].origin.x);
    try testing.expectEqual(6, view.frames[1].alternate.?.x);
    try testing.expectEqual(red, view.frames[2].bitmap.?.at(0, 0).*);
    try testing.expectEqual(.shell, view.hit(.{}, .{}).part);
    try testing.expectEqual(.empty, view.hit(.{ .scope = 1 }, .{ .y = 4 }).part);
    try testing.expectEqual(3, view.sizes[0].width);
    try testing.expectEqual(2, view.sizes[0].lines);
    try testing.expectEqual(1, view.sizes[0].first);
    try testing.expectEqual(1, view.sizes[0].visible);
    try testing.expectEqual(t.Point{ .x = 2, .y = 3 }, view.hit(.{}, .{ .x = 5, .y = 7 }).point);
    const link = view.hit(dialogue, .{ .x = 9, .y = 9 });
    try testing.expectEqual(.balloon, link.part);
    try testing.expectEqual(@as(?u32, 1), link.label);
    try testing.expectEqual(t.Point{ .x = 6, .y = 6 }, link.point);
    try testing.expectEqual(t.Point{ .x = -6, .y = 80 }, view.local(dialogue, .{ .x = -9, .y = 120 }).?);
    try testing.expectEqual(null, view.hit(dialogue, .{ .x = 9, .y = 24 }).label);
    try testing.expectEqual(null, view.hit(dialogue, .{ .x = 134, .y = 9 }).label);
    try testing.expectEqual(.empty, view.hit(.{}, .{ .x = 9, .y = 9 }).part);
}

test "scene retains hidden and missing frames from launch and permits balloon-only speech" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    var actors = [_]t.Actor{ .{ .surface = -1 }, .{ .scope = 1, .surface = 10 } };
    const scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = "", .alpha = "full" };
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const empty = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(4, empty.frames.len);
    for (empty.frames) |frame| try testing.expect(frame.bitmap == null);
    try testing.expectEqual(0, empty.sizes.len);
    actors[1].text = "Hello";
    const buddy = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(0, buddy.sizes[0].width);
    try testing.expectEqual(1, buddy.sizes[0].scope);
    try testing.expectEqual(.balloon, buddy.hit(.{ .scope = 1, .part = .balloon }, .{ .x = 20, .y = 20 }).part);
    try testing.expectEqual(.empty, buddy.hit(.{ .scope = 1 }, .{ .x = 20, .y = 20 }).part);
    actors[1].text = "";
    try swatch(a, tmp.dir, "surface0.png", 4, 4, red);
    actors[0].surface = 0;
    const alone = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(1, alone.sizes.len);
    try testing.expectEqual(red, alone.frames[0].bitmap.?.at(0, 0).*);
    actors[0].surface = -1;
    actors[0].text = "Hello";
    const speech = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(1, speech.sizes.len);
    try testing.expectEqual(1, speech.sizes[0].lines);
    try testing.expect(speech.frames[0].bitmap == null);
    try testing.expectEqual(.balloon, speech.hit(.{ .part = .balloon }, .{ .x = 20, .y = 20 }).part);
}

test "scene retains Shell policy without any surface and reloads it on installation" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data =
        \\balloon.dontmove,true
        \\char2.balloon.alignment,right
        \\char2.balloon.offsetxr,14
        \\char2.balloon.offsetyr,-5
    });
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var scene: t.Scene = .{
        .actors = &.{.{ .scope = 2, .surface = -1, .wait = true }},
        .shell = path,
        .balloon = "",
        .ghost_descriptor = "char2.balloon.alignment,left\n",
    };
    const first = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expect(first.frames[1].locked and first.frames[1].right);
    try testing.expectEqual(t.Point{ .x = -14, .y = -5 }, first.frames[1].origin);
    _ = pool.reset(.free_all);
    try tmp.dir.deleteFile(io, "descript.txt");
    const cached = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expect(cached.frames[1].locked and cached.frames[1].right);
    try testing.expectEqual(t.Point{ .x = -14, .y = -5 }, cached.frames[1].origin);
    scene.shell_revision += 1;
    const refreshed = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expect(!refreshed.frames[1].locked and !refreshed.frames[1].right);
    try testing.expectEqual(-320, refreshed.frames[1].origin.x);
}

test "scene selects matching directional art, sidecar placement and local links" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\norigin.x,5\norigin.y,5\nfont.height,12\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloons5s.txt", .data = "origin.x,25\norigin.y,8\nwindowposition.y,13\n" });
    try swatch(a, tmp.dir, "surface0.png", 4, 6, red);
    try swatch(a, tmp.dir, "balloons4.png", 96, 60, red);
    try swatch(a, tmp.dir, "balloons5.png", 74, 64, blue);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var actors = [_]t.Actor{.{
        .balloon = 4,
        .balloon_position = .{ .alignment = .right },
        .balloon_right = false,
        .text = "Go",
        .links = &.{.{ .id = "go", .label = "Go" }},
        .spans = &.{.{ .start = 0, .end = 2, .label = 0 }},
    }};
    const scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = path, .alpha = "full" };
    const dialogue: t.WindowId = .{ .part = .balloon };
    const forced = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expect(forced.frames[1].right and forced.frames[1].alternate == null);
    try testing.expectEqual(t.Point{ .x = 4, .y = 13 }, forced.frames[1].origin);
    try testing.expectEqual(blue, forced.frames[1].bitmap.?.at(0, 0).*);
    try testing.expectEqual(74, forced.frames[1].bitmap.?.width);
    try testing.expectEqual(@as(?u32, 0), forced.hit(dialogue, .{ .x = 26, .y = 9 }).label);
    try testing.expectEqual(null, forced.hit(dialogue, .{ .x = 6, .y = 6 }).label);

    actors[0].balloon = 5;
    actors[0].balloon_position.alignment = .none;
    const auto = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expect(!auto.frames[1].right and auto.frames[1].alternate != null);
    try testing.expectEqual(-96, auto.frames[1].origin.x);
    try testing.expectEqual(red, auto.frames[1].bitmap.?.at(0, 0).*);
    try testing.expectEqual(@as(?u32, 0), auto.hit(dialogue, .{ .x = 6, .y = 6 }).label);

    actors[0].balloon_position.alignment = .bottom;
    const bottom = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(blue, bottom.frames[1].bitmap.?.at(0, 0).*);
    try testing.expectEqual(19, bottom.frames[1].origin.y);
    actors[0].balloon_position.alignment = .none;
    try tmp.dir.writeFile(io, .{ .sub_path = "balloons5s.txt", .data = "windowposition.x,top\n" });
    const top = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(blue, top.frames[1].bitmap.?.at(0, 0).*);
    try testing.expectEqual(-64, top.frames[1].origin.y);

    try tmp.dir.deleteFile(io, "balloons5.png");
    try swatch(a, tmp.dir, "balloons1.png", 120, 64, blue);
    actors[0].balloon = 4;
    actors[0].balloon_right = true;
    const missing = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expect(missing.frames[1].right);
    try testing.expectEqual(red, missing.frames[1].bitmap.?.at(0, 0).*);
    try testing.expectEqual(4, missing.frames[1].origin.x);
    try testing.expectEqual(-96, missing.frames[1].alternate.?.x);
    try testing.expectEqual(null, missing.frames[1].alternate_size);
}

test "scene keeps scaled side balloons on their own default baseline across flips and missing art" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,full\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloonk4s.txt", .data = "windowposition.y,20\n" });
    try swatch(a, tmp.dir, "surface0.png", 80, 60, red);
    try swatch(a, tmp.dir, "balloons1.png", 100, 122, blue);
    try swatch(a, tmp.dir, "balloonk0.png", 100, 61, red);
    try swatch(a, tmp.dir, "balloonk4.png", 100, 81, red);
    try swatch(a, tmp.dir, "balloonk5.png", 100, 71, blue);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var actor: t.Actor = .{ .scope = 1, .balloon = 4, .wait = true };
    const scene: t.Scene = .{ .actors = (&actor)[0..1], .shell = path, .balloon = path, .alpha = "full", .balloon_scale = 150 };
    const left = (try renderer.draw(io, testing.allocator, a, scene)).frames[1];
    try testing.expectEqual(0, left.origin.y);
    // k1 is absent: use k0, not s1. Both heights are scaled before subtraction.
    try testing.expectEqual(-15, left.alternate.?.y);
    actor.balloon_right = true;
    const right = (try renderer.draw(io, testing.allocator, a, scene)).frames[1];
    try testing.expectEqual(-15, right.origin.y);
    try testing.expectEqual(0, right.alternate.?.y);

    try tmp.dir.deleteFile(io, "balloonk5.png");
    try swatch(a, tmp.dir, "balloonk1.png", 100, 70, blue);
    actor.balloon_position = .{ .alignment = .right, .y = .{ .value = 0, .relative = false } };
    const reused = (try renderer.draw(io, testing.allocator, a, scene)).frames[1];
    try testing.expectEqual(14, reused.origin.y);
}

test "scene predicts each automatic side from its own artwork before and after flipping" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloons1s.txt", .data = "windowposition.x,30\nwindowposition.y,-9\n" });
    try swatch(a, tmp.dir, "surface0.png", 80, 6, red);
    try swatch(a, tmp.dir, "balloons0.png", 350, 64, red);
    try swatch(a, tmp.dir, "balloons1.png", 350, 64, blue);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var actors = [_]t.Actor{.{ .wait = true }};
    var scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = path, .alpha = "full" };

    // At x=350 on an 800px monitor the left image fits exactly. The
    // right one overflows by 10px, regardless of the currently painted side.
    const initial = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{ .x = -350 }, initial.frames[1].origin);
    try testing.expectEqual(t.Point{ .x = 110, .y = -9 }, initial.frames[1].alternate.?);
    try testing.expectEqual(null, initial.frames[1].alternate_size);
    actors[0].balloon_right = true;
    const right = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{ .x = 110, .y = -9 }, right.frames[1].origin);
    try testing.expectEqual(t.Point{ .x = -350 }, right.frames[1].alternate.?);

    try swatch(a, tmp.dir, "balloons1.png", 301, 81, blue);
    scene.balloon_scale = 150;
    actors[0].balloon_right = false;
    const scaled_left = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{ .x = 125, .y = -13 }, scaled_left.frames[1].alternate.?);
    try testing.expectEqual(t.Point{ .x = 451, .y = 121 }, scaled_left.frames[1].alternate_size.?);
    actors[0].balloon_right = true;
    const scaled_right = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{ .x = -525 }, scaled_right.frames[1].alternate.?);
    try testing.expectEqual(t.Point{ .x = 525, .y = 96 }, scaled_right.frames[1].alternate_size.?);
}

test "scene takes live animation and wardrobe selections only, including in-place changes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try swatch(a, tmp.dir, "surface0.png", 2, 1, red);
    try swatch(a, tmp.dir, "surface1.png", 1, 1, blue);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "sakura.bindgroup9.default,1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\animation9.interval,bind
        \\animation9.pattern0,overlay,1,0,0,0
        \\animation2.interval,runonce
        \\animation2.pattern0,overlay,1,0,1,0
        \\animation2.pattern1,overlay,-1,0,0,0
        \\}
    });
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var actors = [_]t.Actor{.{}};
    const scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = "", .alpha = "full" };
    const bare = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, red }, bare.frames[0].bitmap.?.pixels);
    var frames = [_]sm.Frame{.{ .animation = 2, .pattern = 0 }};
    var binds = [_]u32{9};
    actors[0].frames = &frames;
    actors[0].binds = &binds;
    const active = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ blue, blue }, active.frames[0].bitmap.?.pixels);
    frames[0].pattern = 1;
    const stopped = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ blue, red }, stopped.frames[0].bitmap.?.pixels);
    binds[0] = 3;
    const changed = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, red }, changed.frames[0].bitmap.?.pixels);
    binds[0] = 9;
    actors[0].unbinds = &.{9};
    const unbound = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, red }, unbound.frames[0].bitmap.?.pixels);
}

test "scene predicts independent balloon anchors across flips with paired or one-sided artwork" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\animation1.interval,never
        \\animation1.pattern0,move,0,0,100,-1
        \\}
    });
    try swatch(a, tmp.dir, "surface0.png", 8, 12, red);
    try swatch(a, tmp.dir, "balloons0.png", 64, 42, blue);
    var actor: t.Actor = .{ .frames = &.{.{ .animation = 1, .pattern = 0 }}, .wait = true };
    var scene: t.Scene = .{
        .actors = (&actor)[0..1],
        .shell = path,
        .balloon = path,
        .alpha = "full",
        .ghost_descriptor = "sakura.balloon.offsetyl,1048576\nsakura.balloon.offsetyr,1048575\n",
    };
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);

    // The move pushes only the left side past the coordinate limit.
    const base = t.Point{ .x = -64, .y = 1048576 };
    const moved = t.Point{ .x = 108, .y = 1048575 };
    for ([_]bool{ false, true }) |paired| {
        if (paired) try swatch(a, tmp.dir, "balloons1.png", 70, 48, red);
        actor.balloon_right = false;
        const left = (try renderer.draw(io, testing.allocator, a, scene)).frames[1];
        try testing.expectEqual(base, left.origin);
        try testing.expectEqual(moved, left.alternate.?);
        actor.balloon_right = true;
        const right = (try renderer.draw(io, testing.allocator, a, scene)).frames[1];
        try testing.expectEqual(moved, right.origin);
        try testing.expectEqual(base, right.alternate.?);
    }

    // Neither anchor can rescue the unused side. Keep the valid dialogue.
    scene.ghost_descriptor = "sakura.balloon.offsetyl,1048577\n";
    const valid = (try renderer.draw(io, testing.allocator, a, scene)).frames[1];
    try testing.expectEqual(t.Point{ .x = 108 }, valid.origin);
    try testing.expectEqual(null, valid.alternate);
}

test "scene anchors dialogue to the base when signed animation expansion exhausts the balloon coordinate range" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\nsakura.balloon.offsety,1040000\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\animation2.interval,never
        \\animation2.pattern0,overlay,1,0,0,0
        \\animation2.collision0,0,0,1,1,Dot
        \\}
    });
    try swatch(a, tmp.dir, "surface0.png", 8, 12, red);
    try swatch(a, tmp.dir, "surface1.png", 1, 1, blue);
    try swatch(a, tmp.dir, "balloons0.png", 64, 42, blue);
    var frames = [_]sm.Frame{.{ .animation = 2, .pattern = 0, .offset = .{ .y = -10000 } }};
    var actors = [_]t.Actor{.{ .frames = &frames, .text = "Hi" }};
    const scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = path, .alpha = "full" };
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);

    const above = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(-10000, above.frames[0].origin.y);
    try testing.expectEqualStrings("Dot", above.hit(.{}, .{}).region.name);
    try testing.expectEqual(t.Point{ .x = -64, .y = 1040000 }, above.frames[1].origin);
    try testing.expectEqual(64, above.frames[1].bitmap.?.width);

    // Positive expansion does not change the canvas origin. Bottom
    // placement must use the original base height, not the distant layer.
    actors[0].balloon_position.alignment = .bottom;
    frames[0].offset.y = 10000;
    const below = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(10001, below.frames[0].bitmap.?.height);
    try testing.expectEqualStrings("Dot", below.hit(.{}, .{ .y = 10000 }).region.name);
    try testing.expectEqual(t.Point{ .x = -28, .y = 1040012 }, below.frames[1].origin);
    try testing.expectEqual(64, below.frames[1].bitmap.?.width);
}

test "Shell render switches filter only root poses and preserve locked pixels, binds and overlay movement" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\collision0,0,0,4,4,Body
        \\animation1.interval,never
        \\animation1.pattern0,move,0,0,12,-5
        \\animation2.interval,never
        \\animation2.pattern0,overlay,3,0,1,0
        \\animation4.interval,bind
        \\animation4.pattern0,overlay,3,0,0,1
        \\}
    });
    try swatch(a, tmp.dir, "surface0.png", 4, 4, blue);
    try swatch(a, tmp.dir, "surface3.png", 1, 1, red);
    try swatch(a, tmp.dir, "surface10.png", 2, 2, red);
    var actors = [_]t.Actor{ .{ .surface = 3 }, .{ .scope = 1, .surface = 99 } };
    var scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = "", .alpha = "full" };
    var renderer: Renderer = .{};
    defer renderer.deinit(gpa);
    const raw = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(1, raw.frames[0].bitmap.?.width);
    try testing.expectEqual(2, raw.frames[2].bitmap.?.width);

    scene.shell_locked = true;
    scene.render_policy.defined_only = true;
    const held = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(1, held.frames[0].bitmap.?.width);
    scene.shell_locked = false;
    const filtered = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(4, filtered.frames[0].bitmap.?.width);
    try testing.expectEqual(null, filtered.frames[2].bitmap);

    actors[0] = .{ .binds = &.{4}, .frames = &.{
        .{ .animation = 1, .pattern = 0 },
        .{ .animation = 2, .pattern = 0, .offset = .{ .x = 1 } },
    } };
    const moving = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(t.Point{ .x = 12, .y = -5 }, moving.frames[0].origin);
    scene.render_policy.ignore_seriko_move = true;
    const still = try renderer.draw(io, gpa, a, scene);
    try testing.expectEqual(t.Point{}, still.frames[0].origin);
    try testing.expectEqual(moving.frames[0].bitmap_id, still.frames[0].bitmap_id);
    try testing.expectEqualStrings("Body", still.hit(.{}, .{}).region.name);
    const bitmap = still.frames[0].bitmap.?;
    try testing.expectEqual(blue, bitmap.at(1, 0).*);
    try testing.expectEqual(red, bitmap.at(2, 0).*);
    try testing.expectEqual(red, bitmap.at(0, 1).*);
    scene.render_policy.ignore_seriko_move = false;
    try testing.expectEqual(moving.frames[0].origin, (try renderer.draw(io, gpa, a, scene)).frames[0].origin);
    actors[0] = .{ .surface = 3 };
    try testing.expectEqual(4, (try renderer.draw(io, gpa, a, scene)).frames[0].bitmap.?.width);
    scene.render_policy.defined_only = false;
    try testing.expectEqual(1, (try renderer.draw(io, gpa, a, scene)).frames[0].bitmap.?.width);

    // An unrelated option change must not drop the last legal pose when
    // the current request is missing and the scope has no startup fallback.
    actors[1] = .{ .scope = 2, .surface = 0 };
    _ = try renderer.draw(io, gpa, a, scene);
    actors[1].surface = 99;
    _ = try renderer.draw(io, gpa, a, scene);
    scene.render_policy.defined_only = true;
    const retained = try renderer.draw(io, gpa, a, scene);
    try testing.expect(retained.frames[2].bitmap != null);
    try testing.expectEqual(4, retained.frames[2].bitmap.?.width);
}

test "Shell render switches reposition retained SERIKO pixels and selection geometry only after unlock" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface5
        \\{
        \\element0,overlay,part.png,-2,-1
        \\collision0,-1,0,2,3,Head
        \\animation1.interval,never
        \\animation1.pattern0,move,0,0,10,-5
        \\}
    });
    try swatch(a, tmp.dir, "part.png", 5, 5, red);
    var actors = [_]t.Actor{.{ .scope = 2, .surface = 5, .frames = &.{.{ .animation = 1, .pattern = 0 }} }};
    var scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = "", .alpha = "full" };
    var renderer: Renderer = .{};
    defer renderer.deinit(gpa);
    var source: SelectionSource = .{};
    defer source.detach(io);
    const moved = try source.draw(&renderer, io, gpa, a, scene);
    try testing.expectEqual(t.Point{ .x = 8, .y = -6 }, moved.frames[0].origin);
    actors[0] = .{ .scope = 2, .surface = 99 };
    _ = try source.draw(&renderer, io, gpa, a, scene);
    scene.render_policy.ignore_seriko_move = true;
    scene.shell_locked = true;
    const locked = try source.draw(&renderer, io, gpa, a, scene);
    try testing.expectEqual(t.Point{ .x = 8, .y = -6 }, locked.frames[0].origin);
    scene.shell_locked = false;
    const expected = sm.Clip{ .left = -1, .top = 0, .right = 2, .bottom = 3 };
    const initial = try source.initial(io, gpa, scene, 99, .{ .scope = 2, .render_policy = scene.render_policy }, .{ .name = "Head" });
    try testing.expectEqual(expected, initial orelse return error.MissingSelection);
    const still = try source.draw(&renderer, io, gpa, a, scene);
    try testing.expectEqual(t.Point{ .x = -2, .y = -1 }, still.frames[0].origin);
    try testing.expectEqual(red, still.frames[0].bitmap.?.at(0, 0).*);
    try testing.expectEqualStrings("Head", still.hit(.{ .scope = 2 }, .{ .x = 1, .y = 1 }).region.name);
    scene.render_policy.ignore_seriko_move = false;
    const restored = try source.draw(&renderer, io, gpa, a, scene);
    try testing.expectEqual(t.Point{ .x = 8, .y = -6 }, restored.frames[0].origin);
}

test "retained picture restores an initially ignored SERIKO move for placement, selection and hits" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\collision0,1,1,4,4,Head
        \\animation1.interval,never
        \\animation1.pattern0,move,0,0,10,-5
        \\}
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\n" });
    try swatch(a, tmp.dir, "surface0.png", 8, 8, red);
    try swatch(a, tmp.dir, "balloons0.png", 64, 42, blue);
    var actors = [_]t.Actor{.{
        .frames = &.{.{ .animation = 1, .pattern = 0, .offset = .{ .x = 2, .y = -1 } }},
        .text = "Hi",
        .balloon_position = .{ .alignment = .right },
    }};
    var scene: t.Scene = .{
        .actors = &actors,
        .shell = path,
        .balloon = path,
        .alpha = "full",
        .shell_scale = 200,
        .render_policy = .{ .ignore_seriko_move = true },
    };
    var renderer: Renderer = .{};
    defer renderer.deinit(gpa);
    var source: SelectionSource = .{};
    defer source.detach(io);
    const still = try source.draw(&renderer, io, gpa, a, scene);
    try testing.expectEqual(t.Point{}, still.frames[0].origin);
    try testing.expectEqual(16, still.frames[1].origin.x);
    actors[0].surface = 99;
    actors[0].frames = &.{};
    _ = try source.draw(&renderer, io, gpa, a, scene);
    scene.render_policy.ignore_seriko_move = false;
    const area = try source.initial(io, gpa, scene, 99, .{}, .{ .name = "Head" });
    try testing.expectEqual(sm.Clip{ .left = 13, .top = -5, .right = 16, .bottom = -2 }, area.?);
    const moved = try source.draw(&renderer, io, gpa, a, scene);
    try testing.expectEqual(still.frames[0].bitmap_id, moved.frames[0].bitmap_id);
    try testing.expectEqual(t.Point{ .x = 24, .y = -12 }, moved.frames[0].origin);
    try testing.expectEqual(40, moved.frames[1].origin.x);
    const hit = moved.hit(.{}, .{ .x = 2, .y = 2 });
    try testing.expectEqual(t.Point{ .x = 13, .y = -5 }, hit.point);
    try testing.expectEqualStrings("Head", hit.region.name);
}

test "scene rejects extreme SERIKO move origins before caching even when dialogue and zoom change later" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\collision0,0,0,8,8,Body
        \\animation2.interval,never
        \\animation2.pattern0,move,0,0,0,0
        \\animation2.pattern1,move,0,0,140000,-140000
        \\}
        \\surface1
        \\{
        \\collision0,0,0,12,8,Hat
        \\animation2.interval,never
        \\animation2.pattern0,move,0,0,0,0
        \\}
    });
    try swatch(a, tmp.dir, "surface0.png", 8, 8, red);
    try swatch(a, tmp.dir, "surface1.png", 12, 8, blue);
    try swatch(a, tmp.dir, "balloons0.png", 64, 42, blue);
    var frames = [_]sm.Frame{.{ .animation = 2, .pattern = 0, .offset = .{ .y = 2000000 } }};
    var actors = [_]t.Actor{.{ .frames = &frames, .text = "Hi" }};
    var scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = path, .alpha = "full" };
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const cold = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{}, cold.frames[0].origin);
    try testing.expectEqual(t.Point{ .x = -64 }, cold.frames[1].origin);
    try testing.expectEqual(64, cold.frames[1].bitmap.?.width);

    // The pattern and script delta separately fit. Together they exceed
    // the placement range only after zooming a cached picture to 400%.
    actors[0].text = "";
    scene.shell_scale = 25;
    frames[0] = .{ .animation = 2, .pattern = 1, .offset = .{ .x = 130000, .y = -130000 } };
    const quiet = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{}, quiet.frames[0].origin);
    actors[0].text = "Hi";
    scene.shell_scale = 400;
    scene.balloon_scale = 400;
    const zoom = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{}, zoom.frames[0].origin);
    try testing.expectEqualStrings("Body", zoom.hit(.{}, .{}).region.name);
    try testing.expectEqual(t.Point{ .x = -256 }, zoom.frames[1].origin);
    try testing.expectEqual(256, zoom.frames[1].bitmap.?.width);

    // A valid movement can also collide with a separately valid Ghost
    // balloon offset. Keep the logical anchor instead of losing speech.
    scene.ghost_descriptor = "sakura.balloon.offsetx,-65000\n";
    frames[0] = .{ .animation = 2, .pattern = 0, .offset = .{ .x = 250000 } };
    const distant = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(1000000, distant.frames[0].origin.x);
    try testing.expectEqualStrings("Body", distant.hit(.{}, .{}).region.name);
    try testing.expectEqual(-65256, distant.frames[1].origin.x);
    try testing.expectEqual(256, distant.frames[1].bitmap.?.width);

    // The ignored move may never have passed placement validation. Enabling
    // movement later must not install that unsafe origin on the retained pose.
    scene.render_policy.ignore_seriko_move = true;
    frames[0].offset.x = std.math.maxInt(i32);
    const ignored = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{}, ignored.frames[0].origin);
    actors[0].surface = 99;
    scene.render_policy.ignore_seriko_move = false;
    const retained = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(ignored.frames[0].bitmap_id, retained.frames[0].bitmap_id);
    try testing.expectEqual(t.Point{}, retained.frames[0].origin);
    try testing.expectEqualStrings("Body", retained.hit(.{}, .{}).region.name);

    // A movement error, unlike a missing file, becomes recoverable when the
    // user disables SERIKO move. Retry the requested pixels and their hits.
    actors[0].surface = 1;
    frames[0] = .{ .animation = 2, .pattern = 0, .offset = .{ .x = 2000000 } };
    const rejected = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqualStrings("Body", rejected.hit(.{}, .{}).region.name);
    scene.render_policy.ignore_seriko_move = true;
    const retried = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(48, retried.frames[0].bitmap.?.width);
    try testing.expectEqualStrings("Hat", retried.hit(.{}, .{}).region.name);
}

test "scene bounds oversized display zoom independently for shell and balloon without moving hit targets" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\nwindowposition.y,10\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\surface0
        \\{
        \\element0,overlay,part.png,0,-100
        \\}
    });
    try swatch(a, tmp.dir, "part.png", 10, 1500, red);
    try swatch(a, tmp.dir, "balloons0.png", 10, 2048, blue);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var scene: t.Scene = .{
        .actors = &.{.{ .wait = true }},
        .shell = path,
        .balloon = path,
        .alpha = "full",
    };
    const initial = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{ .y = -100 }, initial.frames[0].origin);
    try testing.expectEqual(t.Point{ .x = -10, .y = 10 }, initial.frames[1].origin);
    scene.shell_scale = 300;
    scene.balloon_scale = 300;
    const zoomed = try renderer.draw(io, testing.allocator, a, scene);
    // A 273% Shell and 200% Balloon fit the resampler. The Balloon
    // remains 20 display pixels below logical Shell y=0.
    const dialogue: t.WindowId = .{ .part = .balloon };
    try testing.expectEqual(t.Point{ .y = -273 }, zoomed.frames[0].origin);
    try testing.expectEqual(t.Point{ .x = -20, .y = 20 }, zoomed.frames[1].origin);
    try testing.expectEqual(20, zoomed.frames[1].alternate.?.y);
    try testing.expectEqual(.empty, zoomed.hit(dialogue, .{ .x = 19, .y = -1 }).part);
    try testing.expectEqual(.balloon, zoomed.hit(dialogue, .{ .x = 19 }).part);
    try testing.expectEqual(t.Point{ .x = 9, .y = 2047 }, zoomed.hit(dialogue, .{ .x = 19, .y = 4095 }).point);
    const bottom = zoomed.hit(.{}, .{ .x = 26, .y = 4094 });
    try testing.expectEqual(.shell, bottom.part);
    try testing.expectEqual(t.Point{ .x = 9, .y = 1399 }, bottom.point);
    try testing.expectEqual(.empty, zoomed.hit(.{}, .{ .x = 26, .y = 4095 }).part);
    scene.shell_scale = 50;
    const small = try renderer.draw(io, testing.allocator, a, scene);
    const extremes: t.Point = .{ .x = std.math.maxInt(i32), .y = std.math.minInt(i32) };
    try testing.expectEqual(extremes, small.local(.{}, extremes).?);
    try testing.expectEqual(t.Point{ .x = -16, .y = -120 }, small.local(.{}, .{ .x = -8, .y = -10 }).?);
}

test "scene keeps full zoom and speech ownership for sparse scopes without a shared canvas" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try swatch(a, tmp.dir, "surface0.png", 1024, 1, red);
    try swatch(a, tmp.dir, "balloons0.png", 64, 42, blue);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\nsakura.balloon.offsetx,-100000\n" });
    var actors: [t.max_scopes]t.Actor = undefined;
    for (&actors, 0..) |*actor, i| actor.* = .{ .scope = @intCast(std.math.maxInt(u32) - i) };
    actors[actors.len - 1] = .{ .wait = true, .speech = .{ .serial = 1 }, .balloon_position = .{ .locked = true } };
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const view = try renderer.draw(io, testing.allocator, a, .{
        .actors = &actors,
        .shell = path,
        .shell_scale = 300,
        .balloon = path,
        .alpha = "full",
    });
    try testing.expectEqual(2 * actors.len, view.frames.len);
    try testing.expectEqual(@as(t.ScopeMask, 1) << (actors.len - 1), view.speech_slots);
    try testing.expectEqual(-100064, view.frames[1].origin.x);
    try testing.expect(view.frames[1].locked);
    try testing.expectEqual(.balloon, view.hit(.{ .part = .balloon }, .{}).part);
    for (0..actors.len) |i| {
        const scope = actors[actors.len - 1 - i].scope;
        const body = view.frames[2 * i];
        try testing.expectEqual(t.WindowId{ .scope = scope }, body.id);
        try testing.expectEqual(t.WindowId{ .scope = scope, .part = .balloon }, view.frames[2 * i + 1].id);
        try testing.expectEqual(3072, body.bitmap.?.width);
        const hit = view.hit(body.id, .{ .x = 3071 });
        try testing.expectEqual(.shell, hit.part);
        try testing.expectEqual(scope, hit.scope);
    }
}

test "scene Balloon fallback keeps a lone opposite image ahead of later pairs and the default" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\n" });
    try swatch(a, tmp.dir, "balloons0.png", 100, 96, red);
    try swatch(a, tmp.dir, "balloons2.png", 102, 96, red);
    try swatch(a, tmp.dir, "BALLOONK7.PNG", 107, 96, blue);
    var player = @import("player.zig").Player.init(testing.allocator, 0, null);
    defer player.deinit();
    try player.start("\\_q\\1\\b[14,--fallback=bad,--fallback=-1,--fallback=6,--fallback=2]Hi", false, 0);
    _ = try player.step(0);
    const actors = try player.actors(a);
    var scene: t.Scene = .{ .actors = actors, .shell = path, .balloon = path };
    const shown = try renderSpeech(io, a, &scene, &actors[1], .{ .facing = .{ .right = false }, .scroll = 0 });
    try testing.expectEqual(7, shown.id);
    try testing.expectEqual(blue, shown.canvas.bitmap.at(0, 0).*);
    scene.balloon = "";
    const builtin = try renderSpeech(io, a, &scene, &actors[1], .{ .scroll = 0 });
    try testing.expectEqual(14, builtin.id);
    try testing.expectEqual(320, builtin.canvas.bitmap.width);
    scene.balloon = path;
    try player.start("\\C\\1\\b[6,--fallback=2]", false, 1);
    _ = try player.step(1);
    const primary = try renderSpeech(io, a, &scene, &(try player.actors(a))[1], .{ .scroll = 0 });
    try testing.expectEqual(7, primary.id);
    try player.start("\\C\\1\\b[14,--fallback=18]", false, 2);
    _ = try player.step(2);
    const exhausted = try renderSpeech(io, a, &scene, &(try player.actors(a))[1], .{ .scroll = 0 });
    try testing.expectEqual(0, exhausted.id);
    try tmp.dir.deleteFile(io, "balloons0.png");
    try player.start("\\C\\1\\b[14,--fallback=0]", false, 3);
    _ = try player.step(3);
    const nearest = try renderSpeech(io, a, &scene, &(try player.actors(a))[1], .{ .scroll = 0 });
    try testing.expectEqual(7, nearest.id);
}

test "scene uses nearest installed buddy balloon when even the default image is missing" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\n" });
    try swatch(a, tmp.dir, "surface10.png", 5, 4, red);
    try swatch(a, tmp.dir, "balloonS3.png", 64, 42, red);
    try swatch(a, tmp.dir, "BALLOONK6.PNG", 96, 60, blue);
    try swatch(a, tmp.dir, "balloonc5.png", 60, 40, red);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const scene: t.Scene = .{
        .actors = &.{.{ .scope = 1, .surface = 12, .balloon = 5, .wait = true }},
        .shell = path,
        .balloon = path,
        .alpha = "full",
    };
    const view = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(96, view.frames[1].bitmap.?.width);
    try testing.expectEqual(blue, view.frames[1].bitmap.?.at(0, 0).*);
    const hit = view.hit(.{ .scope = 1, .part = .balloon }, .{});
    try testing.expectEqual(.balloon, hit.part);
    try testing.expectEqual(1, hit.scope);
    try testing.expectEqual(red, view.frames[0].bitmap.?.at(0, 0).*);

    // An input-box image alone is not a usable fallback. Keep the Shell alive.
    try tmp.dir.deleteFile(io, "BALLOONK6.PNG");
    try tmp.dir.deleteFile(io, "balloonS3.png");
    const missing = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expect(missing.frames[1].bitmap == null);
    try testing.expectEqual(.shell, missing.hit(.{ .scope = 1 }, .{}).part);
    try testing.expectEqual(.empty, missing.hit(.{ .scope = 1, .part = .balloon }, .{}).part);
}
