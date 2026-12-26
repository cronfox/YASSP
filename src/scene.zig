//! A live scene is painted and hit-tested in the same bitmap coordinates.
const std = @import("std");
const t = @import("live_types.zig");
const shell = @import("surface.zig");
const sm = @import("surface/model.zig");
const image = @import("surface/image.zig");
const Engine = @import("gpu.zig").Engine;
const balloon = @import("balloon.zig");
const paint = @import("balloon/paint.zig");
const positioning = @import("balloon/positioning.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Size = struct {
    scope: u32,
    width: u32,
    height: u32,
    first: u32 = 0,
    lines: u32 = 0,
    visible: u32 = 0,
};

const Target = struct {
    bounds: balloon.model.Rect,
    label: u32,

    fn collect(a: Allocator, result: *const balloon.Result) ![]const Target {
        const clip = result.geometry.valid;
        var targets: std.ArrayList(Target) = .empty;
        for (result.page.runs) |run| {
            const label = run.label orelse continue;
            const bounds: balloon.model.Rect = .{
                .left = @max(clip.left, run.bounds.left),
                .top = @max(clip.top, run.bounds.top),
                .right = @min(clip.right, run.bounds.right),
                .bottom = @min(clip.bottom, run.bounds.bottom),
            };
            if (bounds.left < bounds.right and bounds.top < bounds.bottom)
                try targets.append(a, .{ .bounds = bounds, .label = label });
        }
        return targets.items;
    }
};

const Layer = struct {
    scope: u32,
    bitmap: sm.Bitmap,
    width: u32,
    height: u32,
    // Keep placement signed and wide until the final canvas has been checked.
    x: i64,
    y: i64,
    content: union(enum) {
        shell: struct { origin: t.Point, metadata: *const shell.Metadata },
        balloon: []const Target,
    },

    fn hit(self: *const Layer, p: t.Point) ?t.Hit {
        const x = p.x - self.x;
        const y = p.y - self.y;
        if (x < 0 or y < 0 or x >= self.bitmap.width or y >= self.bitmap.height) return null;
        if (self.bitmap.at(@intCast(x), @intCast(y)).a == 0) return null;
        var point: t.Point = .{
            .x = @intCast(@divTrunc(x * self.width, self.bitmap.width)),
            .y = @intCast(@divTrunc(y * self.height, self.bitmap.height)),
        };
        switch (self.content) {
            .shell => |s| {
                point.x +|= s.origin.x;
                point.y +|= s.origin.y;
                return .{ .part = .shell, .scope = self.scope, .point = point, .region = s.metadata.hit(point.x, point.y) };
            },
            .balloon => |targets| {
                var result: t.Hit = .{ .part = .balloon, .scope = self.scope, .point = point };
                for (targets) |target| {
                    const b = target.bounds;
                    if (point.x >= b.left and point.x < b.right and point.y >= b.top and point.y < b.bottom)
                        result.label = target.label;
                }
                return result;
            },
        }
    }
};

/// Borrows the frame arena and the renderer until the next draw.
pub const View = struct {
    frame: t.Frame,
    sizes: []const Size,
    layers: []const Layer,

    pub fn hit(self: *const View, p: t.Point) t.Hit {
        var i = self.layers.len;
        while (i > 0) {
            i -= 1;
            if (self.layers[i].hit(p)) |result| return result;
        }
        return .{};
    }
};

// surface/image limits either resampled dimension to 4096 pixels. Keep a
// larger native image at 100% rather than shrinking it on a zoom-in.
fn displayScale(bitmap: sm.Bitmap, requested: u32) u32 {
    const extent = @max(bitmap.width, bitmap.height);
    if (requested >= 100 and extent >= 4096) return 100;
    return @min(requested, 4096 * 100 / extent);
}

fn transform(engine: *Engine, gpa: Allocator, a: Allocator, bitmap: sm.Bitmap, percent: u32, alpha: u8) !sm.Bitmap {
    if (percent == 100 and alpha == 255) return bitmap;
    var buf: [4]u8 = undefined;
    const value = std.fmt.bufPrint(&buf, "{d}%", .{percent}) catch unreachable;
    const element = sm.Element{
        .id = 0,
        .method = "overlay",
        .file = "",
        .scale = if (percent == 100) null else .{ .x = value, .y = value },
        .alpha = alpha,
    };
    if (engine.mode != .cpu and percent != 100) {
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

// The Shell parser, collision masks and rendered canvas share one lifetime.
// The display transform has a shorter lifetime, independent of disk loading.
const Picture = struct {
    pool: std.heap.ArenaAllocator,
    metadata: *shell.Metadata,
    canvas: sm.Canvas,
    variant: ?struct { scale: u32, alpha: u8, bitmap: sm.Bitmap } = null,

    fn load(io: Io, gpa: Allocator, scene: t.Scene, id: u32, selection: sm.Selection) !Picture {
        var pool = std.heap.ArenaAllocator.init(gpa);
        errdefer pool.deinit();
        const a = pool.allocator();
        const metadata = try a.create(shell.Metadata);
        metadata.* = .{};
        const canvas = try shell.renderWithOptions(io, a, scene.shell, id, selection, .{
            .alpha = scene.alpha,
            .paint_black = scene.paint_black,
            .no_move = scene.no_move,
            .metadata = metadata,
        });
        return .{ .pool = pool, .metadata = metadata, .canvas = canvas };
    }

    fn releaseVariant(self: *Picture, gpa: Allocator) void {
        if (self.variant) |v| {
            if (v.bitmap.pixels.ptr != self.canvas.bitmap.pixels.ptr) gpa.free(v.bitmap.pixels);
            self.variant = null;
        }
    }

    fn deinit(self: *Picture, gpa: Allocator) void {
        self.releaseVariant(gpa);
        self.pool.deinit();
    }

    fn display(self: *Picture, gpa: Allocator, engine: *Engine, requested: u32, alpha: u8) !sm.Canvas {
        const percent = displayScale(self.canvas.bitmap, requested);
        if (self.variant == null or self.variant.?.scale != percent or self.variant.?.alpha != alpha) {
            self.releaseVariant(gpa);
            // Do not initialize the optional's payload until its pixels exist.
            const bitmap = try transform(engine, gpa, gpa, self.canvas.bitmap, percent, alpha);
            self.variant = .{ .scale = percent, .alpha = alpha, .bitmap = bitmap };
        }
        return .{
            .bitmap = self.variant.?.bitmap,
            .x = try scaled(self.canvas.x, percent),
            .y = try scaled(self.canvas.y, percent),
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

    fn init(gpa: Allocator, scene: t.Scene, actor: *const t.Actor) !Request {
        var pool = std.heap.ArenaAllocator.init(gpa);
        errdefer pool.deinit();
        const a = pool.allocator();
        const path = try a.dupe(u8, scene.shell);
        const selection: sm.Selection = .{
            // Wardrobe and Motion already supplied the live state.
            .defaults = false,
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
        if (self.id != actor.surface or self.alpha != shell.alphaMode(scene.alpha orelse "0") or
            self.paint_black != scene.paint_black or self.no_move != scene.no_move or
            !std.mem.eql(u32, s.binds, actor.binds) or !std.mem.eql(u32, s.unbinds, actor.unbinds) or
            s.frames.len != actor.frames.len) return false;
        for (s.frames, actor.frames) |old, new| if (!std.meta.eql(old, new)) return false;
        return true;
    }

    fn resolve(self: *const Request, io: Io, gpa: Allocator, scene: t.Scene, retain: bool) !?Picture {
        var selection = self.selection;
        var id = self.id;
        while (true) {
            return Picture.load(io, gpa, scene, id, selection) catch |err| switch (err) {
                error.AnimationNotFound, error.PatternNotFound => {
                    if (selection.frames.len == 0) return err;
                    selection.frames = &.{};
                    continue;
                },
                error.SurfaceNotFound, error.FileNotFound => {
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

const Slot = struct {
    request: ?Request = null,
    picture: ?Picture = null,
    seen: bool = false,

    fn deinit(self: *Slot, gpa: Allocator) void {
        if (self.request) |*key| key.pool.deinit();
        if (self.picture) |*picture| picture.deinit(gpa);
    }

    fn update(self: *Slot, io: Io, gpa: Allocator, scene: t.Scene, actor: *const t.Actor) !void {
        self.seen = true;
        if (self.request) |*key| {
            if (key.shell_revision != scene.shell_revision or !std.mem.eql(u8, key.path, scene.shell)) {
                self.deinit(gpa);
                self.* = .{ .seen = true };
            } else if (key.matches(scene, actor)) return;
        }
        if (actor.surface < 0) return;
        var next = try Request.init(gpa, scene, actor);
        errdefer next.pool.deinit();
        if (try next.resolve(io, gpa, scene, self.picture != null)) |picture| {
            if (self.picture) |*old| old.deinit(gpa);
            self.picture = picture;
        }
        if (self.request) |*key| key.pool.deinit();
        self.request = next;
    }
};

// Use the same scope fallback stems as the Balloon loader. A pack may
// contain only selected body IDs; input boxes are never dialogue images.
fn alternateBalloon(io: Io, a: Allocator, path: t.Bytes, scope: u32, requested: u32) !u32 {
    const defaults = try balloon.names.backgrounds(a, scope, 0, false);
    var loader = try shell.Loader.open(io, a, path);
    defer loader.close();
    var best: ?u32 = null;
    var distance: u64 = std.math.maxInt(u64);
    for (loader.entries) |entry| {
        if (entry.kind != .file and entry.kind != .unknown) continue;
        if (!std.ascii.endsWithIgnoreCase(entry.name, ".png")) continue;
        const stem = entry.name[0 .. entry.name.len - 4];
        for (defaults) |name| {
            const prefix = name[0 .. name.len - "0.png".len];
            if (!std.ascii.startsWithIgnoreCase(stem, prefix)) continue;
            const digits = stem[prefix.len..];
            if (digits.len == 0 or digits.len > 10 or (digits.len > 1 and digits[0] == '0')) continue;
            if (std.mem.findNone(u8, digits, "0123456789") != null) continue;
            const id = std.fmt.parseUnsigned(u32, digits, 10) catch continue;
            if (id == requested) continue;
            if (id == 0) return 0;
            const delta = @abs(@as(i64, id) - requested);
            if (delta < distance or (delta == distance and id < best.?)) {
                best = id;
                distance = delta;
            }
        }
    }
    return best orelse error.BalloonNotFound;
}

fn renderSpeech(io: Io, a: Allocator, path: t.Bytes, actor: *const t.Actor) !?balloon.Result {
    if (actor.balloon < 0 or (actor.text.len == 0 and actor.links.len == 0 and !actor.wait and !actor.marker)) return null;
    const labels = try a.alloc(balloon.model.Label, actor.links.len);
    for (labels, actor.links) |*label, link| {
        label.* = .{ .text = link.label, .kind = if (link.anchor) .anchor else .choice };
    }
    var options: balloon.Options = .{
        .scope = actor.scope,
        .text = actor.text,
        .spans = actor.spans,
        .labels = labels,
        .selected = actor.selected,
        .scroll = actor.scroll,
        .marker = actor.marker,
        .wait = actor.wait,
        .optional_wait = true,
    };
    var id: u32 = @intCast(actor.balloon);
    if (path.len == 0) return try balloon.plain(a, id, options);
    while (true) {
        return balloon.render(io, a, path, id, options) catch |err| switch (err) {
            error.BalloonNotFound => {
                if (id != actor.balloon) return err;
                id = try alternateBalloon(io, a, path, actor.scope, id);
                continue;
            },
            error.BalloonPartNotFound => {
                if (!options.marker) return err;
                options.marker = false;
                continue;
            },
            else => return err,
        };
    }
}

const Layout = struct {
    engine: *Engine,
    gpa: Allocator,
    layers: std.ArrayList(Layer),
    sizes: std.ArrayList(Size),
    baseline: ?i64 = null,
    left: i64 = 0,
    top: i64 = 0,
    right: i64 = 0,
    bottom: i64 = 0,
    has_shell: bool = false,

    fn add(self: *Layout, a: Allocator, actor: *const t.Actor, picture: ?*const Picture, character: sm.Canvas, bubble: ?balloon.Result, balloon_scale: u32) !void {
        const visible = picture != null and actor.surface >= 0;
        if (!visible and bubble == null) return;
        const original = if (picture) |pic| pic.canvas else character;
        var size: Size = .{
            .scope = actor.scope,
            .width = if (visible) original.bitmap.width else 0,
            .height = if (visible) original.bitmap.height else 0,
        };
        if (self.baseline == null) self.baseline = @as(i64, character.y) + character.bitmap.height;
        const start = self.layers.items.len;
        if (visible) {
            self.has_shell = true;
            self.layers.appendAssumeCapacity(.{
                .scope = actor.scope,
                .bitmap = character.bitmap,
                .width = size.width,
                .height = size.height,
                .x = 0,
                .y = 0,
                .content = .{ .shell = .{
                    .origin = .{ .x = original.x, .y = original.y },
                    .metadata = picture.?.metadata,
                } },
            });
        }
        if (bubble) |b| {
            size.first = b.page.first;
            size.lines = b.page.lines;
            size.visible = b.page.visible;
            const percent = displayScale(b.canvas.bitmap, balloon_scale);
            const bitmap = try transform(self.engine, self.gpa, a, b.canvas.bitmap, percent, 255);
            var geo = b.geometry;
            geo.offset.x = try scaled(geo.offset.x, percent);
            geo.offset.y = try scaled(geo.offset.y, percent);
            const meta = if (picture) |pic| pic.metadata else &shell.Metadata{};
            const pos = try positioning.place(meta.descriptor, meta.surface, actor.scope, b.id, character, bitmap, geo);
            self.layers.appendAssumeCapacity(.{
                .scope = actor.scope,
                .bitmap = bitmap,
                .width = b.canvas.bitmap.width,
                .height = b.canvas.bitmap.height,
                .x = @as(i64, pos.x) + actor.balloon_offset.x,
                .y = @as(i64, pos.y) + actor.balloon_offset.y,
                .content = .{ .balloon = try Target.collect(a, &b) },
            });
        }
        self.sizes.appendAssumeCapacity(size);

        // Each new character and its balloon fit to the left of the whole
        // previous group. Scripted movement is applied after automatic layout.
        const group = self.layers.items[start..];
        var end: i64 = character.bitmap.width;
        for (group) |layer| end = @max(end, layer.x + layer.bitmap.width);
        const x = if (start == 0) @as(i64, character.x) else self.left - 12 - end;
        const y = self.baseline.? - character.bitmap.height;
        for (group, start..) |*layer, i| {
            layer.x += x + actor.offset.x;
            layer.y += y + actor.offset.y;
            self.left = if (i == 0) layer.x else @min(self.left, layer.x);
            self.top = if (i == 0) layer.y else @min(self.top, layer.y);
            self.right = if (i == 0) layer.x + layer.bitmap.width else @max(self.right, layer.x + layer.bitmap.width);
            self.bottom = if (i == 0) layer.y + layer.bitmap.height else @max(self.bottom, layer.y + layer.bitmap.height);
        }
    }

    fn compose(self: *Layout, a: Allocator) !View {
        const width = std.math.cast(u32, @max(1, self.right - self.left)) orelse return error.InvalidImageSize;
        const height = std.math.cast(u32, @max(1, self.bottom - self.top)) orelse return error.InvalidImageSize;
        const origin: t.Point = .{
            .x = std.math.cast(i32, self.left) orelse return error.InvalidImageSize,
            .y = std.math.cast(i32, self.top) orelse return error.InvalidImageSize,
        };
        const bitmap = try sm.Bitmap.init(a, width, height);
        for (self.layers.items) |*layer| {
            layer.x -= self.left;
            layer.y -= self.top;
        }
        if (!self.engine.compose(bitmap, self.layers.items)) {
            @memset(bitmap.pixels, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
            for (self.layers.items) |layer| {
                paint.image(bitmap, layer.bitmap, .{ .x = @intCast(layer.x), .y = @intCast(layer.y) }, true);
            }
        }
        return .{ .frame = .{ .bitmap = bitmap, .origin = origin }, .sizes = self.sizes.items, .layers = self.layers.items };
    }
};

pub const Renderer = struct {
    slots: std.array_hash_map.Auto(u32, Slot) = .empty,
    started: bool = false,
    engine: Engine = .{},

    pub fn deinit(self: *Renderer, gpa: Allocator) void {
        self.engine.deinit(gpa);
        for (self.slots.values()) |*slot| slot.deinit(gpa);
        self.slots.deinit(gpa);
        self.* = .{};
    }

    fn before(_: void, lhs: *const t.Actor, rhs: *const t.Actor) bool {
        return lhs.scope < rhs.scope;
    }

    pub fn draw(self: *Renderer, io: Io, gpa: Allocator, arena: Allocator, scene: t.Scene) !View {
        return self.drawSized(io, gpa, arena, scene) catch |err| {
            // Individually legal zoom levels can exceed the combined window
            // budget. Keep the conversation usable at native size instead.
            if (err != error.SceneTooLarge) return err;
            if (scene.shell_scale <= 100 and scene.balloon_scale <= 100) return error.InvalidImageSize;
            var reduced = scene;
            reduced.shell_scale = @min(100, scene.shell_scale);
            reduced.balloon_scale = @min(100, scene.balloon_scale);
            return self.drawSized(io, gpa, arena, reduced) catch |retry_err| switch (retry_err) {
                error.SceneTooLarge => error.InvalidImageSize,
                else => retry_err,
            };
        };
    }

    fn drawSized(self: *Renderer, io: Io, gpa: Allocator, arena: Allocator, scene: t.Scene) !View {
        const actors = try arena.alloc(*const t.Actor, scene.actors.len);
        for (actors, scene.actors) |*ptr, *actor| ptr.* = actor;
        std.mem.sortUnstable(*const t.Actor, actors, {}, before);
        var layout: Layout = .{
            .engine = &self.engine,
            .gpa = gpa,
            .layers = .initBuffer(try arena.alloc(Layer, actors.len * 2)),
            .sizes = .initBuffer(try arena.alloc(Size, actors.len)),
        };
        const shell_scale = std.math.clamp(scene.shell_scale, 25, 400);
        const balloon_scale = std.math.clamp(scene.balloon_scale, 25, 400);
        for (self.slots.values()) |*slot| slot.seen = false;
        for (actors) |actor| {
            const entry = try self.slots.getOrPut(gpa, actor.scope);
            const slot = entry.value_ptr;
            if (!entry.found_existing) slot.* = .{};
            if (slot.seen) return error.DuplicateScope;
            try slot.update(io, gpa, scene, actor);
            const b = try renderSpeech(io, arena, scene.balloon, actor);
            if (actor.surface < 0 and b == null) continue;
            const character: sm.Canvas = if (slot.picture) |*picture|
                try picture.display(gpa, &self.engine, shell_scale, actor.alpha)
            else
                .{ .bitmap = .{ .width = 0, .height = 0, .pixels = &.{} } };
            try layout.add(arena, actor, if (slot.picture) |*picture| picture else null, character, b, balloon_scale);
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
        if (!self.started and !layout.has_shell) return error.SurfaceNotFound;
        const view = layout.compose(arena) catch |err| switch (err) {
            error.InvalidImageSize => return error.SceneTooLarge,
            else => return err,
        };
        self.started = true;
        return view;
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
    try testing.expectEqual(blue, before.frame.bitmap.at(0, 0).*);
    try swatch(a, tmp.dir, "surface0.png", 2, 2, red);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data = "surface0\n{\ncollision0,0,0,1,1,New\n}\n" });
    scene.shell_revision += 1;
    const after = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(red, after.frame.bitmap.at(0, 0).*);
    try testing.expectEqualStrings("New", after.hit(.{}).region.name);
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
    var actors = [_]t.Actor{.{ .surface = 4, .offset = .{ .x = 7, .y = -6 } }};
    var scene: t.Scene = .{ .actors = &actors, .shell = try a.dupe(u8, path), .balloon = "", .alpha = "full" };
    const first = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(t.Point{ .x = 5, .y = -7 }, first.frame.origin);
    try testing.expectEqual(t.Point{ .x = -2, .y = -1 }, first.hit(.{}).point);
    try testing.expectEqual(3, first.frame.bitmap.width);
    try testing.expectEqual(2, first.frame.bitmap.height);
    try testing.expectEqual(blue, first.frame.bitmap.at(2, 1).*);
    _ = pool.reset(.free_all);
    scene.shell = path;
    try tmp.dir.deleteFile(io, "part.png");
    actors[0].alpha = 128;
    const cached = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(3, cached.frame.bitmap.width);
    try testing.expectEqual(2, cached.frame.bitmap.height);
    try testing.expectEqual(128, cached.frame.bitmap.at(2, 1).a);
    try testing.expectEqualStrings("Head", cached.hit(.{ .x = 2, .y = 1 }).region.name);
    actors[0].surface = 5;
    actors[0].alpha = 255;
    const swapped = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(3, swapped.frame.bitmap.width);
    try testing.expectEqual(2, swapped.frame.bitmap.height);
    try testing.expectEqual(red, swapped.frame.bitmap.at(2, 1).*);
    try testing.expectEqual(.empty, swapped.hit(.{}).part);
    try testing.expectEqualStrings("", swapped.hit(.{ .x = 2, .y = 1 }).region.name);
    actors[0].surface = 999;
    const retained = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(3, retained.frame.bitmap.width);
    try testing.expectEqual(2, retained.frame.bitmap.height);
    try testing.expectEqual(red, retained.frame.bitmap.at(2, 1).*);
    actors[0].surface = -1;
    const hidden = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(0, hidden.frame.bitmap.at(0, 0).a);
    try testing.expectEqual(.empty, hidden.hit(.{}).part);
}

test "scene reserves the scaled balloon between partners and hits only visible inline text" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "use_self_alpha,1\norigin.x,5\norigin.y,5\nvalidrect.bottom,11\nfont.height,12\n" });
    try swatch(a, tmp.dir, "surface0.png", 3, 4, blue);
    try swatch(a, tmp.dir, "surface10.png", 2, 2, red);
    try swatch(a, tmp.dir, "balloons0.png", 96, 64, blue);
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    var actors = [_]t.Actor{ .{ .scope = 1, .surface = 10 }, .{ .balloon = 6 } };
    const scene: t.Scene = .{ .actors = &actors, .shell = path, .balloon = path, .alpha = "full", .shell_scale = 200, .balloon_scale = 150 };
    const initial = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(0, initial.frame.origin.x + @as(i32, @intCast(initial.frame.bitmap.width)) - 6);
    try testing.expectEqual(.empty, initial.hit(.{}).part);
    try testing.expectEqual(1, initial.hit(.{ .y = 4 }).scope);
    actors[1].wait = true;
    actors[1].text = "old\nGo";
    actors[1].links = &.{ .{ .id = "old", .label = "old" }, .{ .id = "go", .label = "Go", .anchor = true } };
    actors[1].spans = &.{ .{ .start = 0, .end = 3, .label = 0 }, .{ .start = 4, .end = 6, .label = 1 } };
    const view = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(2, view.sizes.len);
    try testing.expectEqual(96, view.frame.bitmap.height);
    try testing.expectEqual(red, view.frame.bitmap.at(0, 4).*);
    try testing.expectEqual(1, view.hit(.{ .y = 4 }).scope);
    try testing.expectEqual(3, view.sizes[0].width);
    try testing.expectEqual(2, view.sizes[0].lines);
    try testing.expectEqual(1, view.sizes[0].first);
    try testing.expectEqual(1, view.sizes[0].visible);
    const x = -view.frame.origin.x;
    try testing.expectEqual(t.Point{ .x = 2, .y = 3 }, view.hit(.{ .x = x + 5, .y = 7 }).point);
    const link = view.hit(.{ .x = x - 144 + 9, .y = 9 });
    try testing.expectEqual(.balloon, link.part);
    try testing.expectEqual(@as(?u32, 1), link.label);
    try testing.expectEqual(t.Point{ .x = 6, .y = 6 }, link.point);
    try testing.expectEqual(null, view.hit(.{ .x = x - 144 + 9, .y = 17 }).label);
    try testing.expectEqual(null, view.hit(.{ .x = x - 10, .y = 9 }).label);
}

test "scene omits absent buddy, permits balloon-only speech and requires a visible surface on launch" {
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
    try testing.expectError(error.SurfaceNotFound, renderer.draw(io, testing.allocator, a, scene));
    try swatch(a, tmp.dir, "surface0.png", 4, 4, red);
    actors[0].surface = 0;
    const alone = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(1, alone.sizes.len);
    try testing.expectEqual(red, alone.frame.bitmap.at(0, 0).*);
    actors[0].surface = -1;
    actors[0].text = "Hello";
    const speech = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqual(1, speech.sizes.len);
    try testing.expectEqual(1, speech.sizes[0].lines);
    try testing.expectEqual(.balloon, speech.hit(.{ .x = 20, .y = 20 }).part);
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
    try testing.expectEqualSlices(sm.Pixel, &.{ red, red }, bare.frame.bitmap.pixels);
    var frames = [_]sm.Frame{.{ .animation = 2, .pattern = 0 }};
    var binds = [_]u32{9};
    actors[0].frames = &frames;
    actors[0].binds = &binds;
    const active = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ blue, blue }, active.frame.bitmap.pixels);
    frames[0].pattern = 1;
    const stopped = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ blue, red }, stopped.frame.bitmap.pixels);
    binds[0] = 3;
    const changed = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, red }, changed.frame.bitmap.pixels);
    binds[0] = 9;
    actors[0].unbinds = &.{9};
    const unbound = try renderer.draw(io, testing.allocator, a, scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, red }, unbound.frame.bitmap.pixels);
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
    try testing.expectEqual(t.Point{ .x = -10, .y = -100 }, initial.frame.origin);
    scene.shell_scale = 300;
    scene.balloon_scale = 300;
    const zoomed = try renderer.draw(io, testing.allocator, a, scene);
    // A 273% Shell and 200% Balloon fit the resampler. The Balloon
    // remains 20 display pixels below logical Shell y=0.
    try testing.expectEqual(t.Point{ .x = -20, .y = -273 }, zoomed.frame.origin);
    try testing.expectEqual(.empty, zoomed.hit(.{ .x = 19, .y = 292 }).part);
    try testing.expectEqual(.balloon, zoomed.hit(.{ .x = 19, .y = 293 }).part);
    try testing.expectEqual(t.Point{ .x = 9, .y = 2047 }, zoomed.hit(.{ .x = 19, .y = 4388 }).point);
    const bottom = zoomed.hit(.{ .x = 46, .y = 4094 });
    try testing.expectEqual(.shell, bottom.part);
    try testing.expectEqual(t.Point{ .x = 9, .y = 1399 }, bottom.point);
    try testing.expectEqual(.empty, zoomed.hit(.{ .x = 46, .y = 4095 }).part);
}

test "excessive combined zoom leaves all actors visible and clickable at native size" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try swatch(a, tmp.dir, "surface0.png", 1024, 1, red);
    var actors: [11]t.Actor = undefined;
    for (&actors, 0..) |*actor, i| actor.* = .{ .scope = @intCast(i) };
    var renderer: Renderer = .{};
    defer renderer.deinit(testing.allocator);
    const view = try renderer.draw(io, testing.allocator, a, .{
        .actors = &actors,
        .shell = path,
        .shell_scale = 300,
        .balloon = "",
        .alpha = "full",
    });
    try testing.expectEqual(11 * 1024 + 10 * 12, view.frame.bitmap.width);
    try testing.expectEqual(10, view.hit(.{}).scope);
    try testing.expectEqual(.shell, view.hit(.{ .x = 11 * 1024 + 10 * 12 - 1 }).part);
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
    try testing.expectEqual(101, view.frame.bitmap.width);
    try testing.expectEqual(blue, view.frame.bitmap.at(0, 0).*);
    try testing.expectEqual(.balloon, view.hit(.{}).part);
    try testing.expectEqual(1, view.hit(.{}).scope);
    try testing.expectEqual(red, view.frame.bitmap.at(96, 0).*);
}
