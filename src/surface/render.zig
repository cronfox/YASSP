const std = @import("std");
const model = @import("model.zig");
const blend = @import("blend.zig");
const image = @import("image.zig");
const Layout = @import("collision.zig").Layout;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Pixel = model.Pixel;
const Bitmap = model.Bitmap;
const Canvas = model.Canvas;
const Pattern = model.Pattern;
const Animation = model.Animation;

pub const Source = struct {
    context: *anyopaque,
    load: *const fn (*anyopaque, Allocator, Bytes, bool) anyerror!Bitmap,
};

const is = std.ascii.eqlIgnoreCase;
const Origin = struct { x: i32 = 0, y: i32 = 0 };

const Bounds = struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i64 = 0,
    bottom: i64 = 0,

    fn include(self: *Bounds, x: i32, y: i32, width: u32, height: u32) void {
        self.left = @min(self.left, x);
        self.top = @min(self.top, y);
        self.right = @max(self.right, @as(i64, x) + width);
        self.bottom = @max(self.bottom, @as(i64, y) + height);
    }
};

pub const Options = struct {
    output: ?Allocator = null,
    layout: ?*Layout = null,
    bytes: usize = 384 * 1024 * 1024,
    work: usize = 8 * 1024 * 1024,
    visits: usize = 16 * 1024,
};

// The source has a separate decoding budget. Charge the renderer's actual
// allocations, including transform intermediates, before touching memory.
// Arena frees need not reclaim storage, so never refund their cost.
const Budget = struct {
    parent: Allocator,
    left: Options,
    denied: bool = false,

    fn spend(self: *Budget, work: usize) !void {
        if (work > self.left.work) return error.RenderLimitExceeded;
        self.left.work -= work;
    }

    fn allocator(self: *Budget) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (len > self.left.bytes) {
            self.denied = true;
            return null;
        }
        self.left.bytes -= len;
        return self.parent.rawAlloc(len, alignment, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(memory, alignment, ret_addr);
    }
};

/// All sources and intermediate canvases belong to the scratch arena. For a
/// long-lived result, write straight RGBA into its owner during conversion.
pub fn compose(arena: Allocator, shell: *const model.Shell, source: Source, id: u32, selection: model.Selection, options: Options) !Canvas {
    var budget: Budget = .{ .parent = arena, .left = options };
    var ctx: Composer = .{ .arena = budget.allocator(), .budget = &budget, .shell = shell, .source = source, .selection = selection };
    const layer = ctx.render(id) catch |err| {
        if (budget.denied) return error.RenderLimitExceeded;
        return err;
    };
    var result = layer.canvas;
    const premultiplied = result.bitmap.pixels;
    if (options.output) |output| result.bitmap.pixels = try output.alloc(Pixel, premultiplied.len);
    for (result.bitmap.pixels, premultiplied) |*out, p| out.* = blend.unpremultiply(p);
    return result;
}

// The shell parser shares immutable slices across ranges. Scan each slice
// once rather than multiplying definition size by the number of surface IDs.
const Scan = struct {
    const Span = struct { address: usize, len: usize };
    seen: std.AutoHashMapUnmanaged(Span, void) = .empty,

    fn first(self: *Scan, budget: *Budget, items: anytype) !bool {
        if (items.len == 0) return false;
        const key: Span = .{ .address = @intFromPtr(items.ptr), .len = items.len };
        if ((try self.seen.getOrPut(budget.allocator(), key)).found_existing) return false;
        try budget.spend(items.len);
        return true;
    }
};

fn isBase(p: *const Pattern, dress: bool) bool {
    // SSP 2.9.52 overlays even pattern0 in a static bind, honoring XY.
    // Only an ordinary animation's base replaces the whole image.
    return !dress and is(p.method, "base");
}

fn numericId(target: Bytes) ?u32 {
    // The shell grammar does not accept Zig's numeric separators.
    if (std.mem.findScalar(u8, target, '_') != null) return null;
    return std.fmt.parseInt(u32, target, 10) catch null;
}

const Layer = struct {
    canvas: Canvas,
    method: blend.Method = .overlay,
    // Only freshly loaded images are straight RGBA; intermediate canvases
    // stay premultiplied, including across nested dress references.
    straight: bool = false,
    alpha: u8 = 255,
    // An ordinary base frame replaces pixels, not the original rectangle.
    frame: ?*const Bounds = null,

    fn draw(self: Layer, dst: Canvas) void {
        const src = self.canvas.bitmap;
        var x0: u32 = 0;
        var y0: u32 = 0;
        var x1 = src.width;
        var y1 = src.height;
        if (self.frame) |f| {
            x0 = @intCast(@max(0, @as(i64, f.left) - self.canvas.x));
            y0 = @intCast(@max(0, @as(i64, f.top) - self.canvas.y));
            x1 = @intCast(@min(src.width, @max(0, f.right - self.canvas.x)));
            y1 = @intCast(@min(src.height, @max(0, f.bottom - self.canvas.y)));
            if (x1 <= x0 or y1 <= y0) return;
        }
        const width = x1 - x0;
        const left: u32 = @intCast(@as(i64, self.canvas.x) + x0 - dst.x);
        const top: u32 = @intCast(@as(i64, self.canvas.y) + y0 - dst.y);
        const stride = dst.bitmap.width;
        // UKADOC reduce: outside the mask opacity is zero, unlike replace.
        if (self.method == .reduce) {
            @memset(dst.bitmap.pixels[0 .. top * stride], clear);
            @memset(dst.bitmap.pixels[(top + src.height) * stride ..], clear);
        }
        for (y0..y1) |y| {
            const row = dst.bitmap.pixels[(top + y - y0) * stride ..][0..stride];
            if (self.method == .reduce) {
                @memset(row[0..left], clear);
                @memset(row[left + src.width ..], clear);
            }
            const input = src.pixels[y * src.width ..][x0..x1];
            const output = row[left..][0..width];
            if (self.straight) {
                for (input, output, 0..) |s, *d, x| {
                    var source = s;
                    if (self.alpha != 255) source.a = @intCast((@as(u16, s.a) * self.alpha + 127) / 255);
                    d.* = blend.applySourceAt(self.method, d.*, source, @intCast(x), @intCast(y));
                }
            } else {
                for (input, output, 0..) |s, *d, x| {
                    const source = if (self.alpha == 255) s else blend.opacity(s, self.alpha);
                    d.* = blend.applyPremultipliedAt(self.method, d.*, source, @intCast(x), @intCast(y));
                }
            }
        }
    }
};

/// Compute bounds once so a succession of extending layers only allocates
/// one output bitmap. Keep signed positions until the extent is validated.
fn flatten(arena: Allocator, layers: []const Layer, origin: Origin) !Canvas {
    if (layers.len == 0) return error.SurfaceNotFound;
    if (layers.len == 1 and layers[0].frame == null) {
        const layer = layers[0];
        const c = layer.canvas;
        if (c.x <= origin.x and c.y <= origin.y and @as(i64, c.x) + c.bitmap.width >= 0 and
            @as(i64, c.y) + c.bitmap.height >= 0 and layer.alpha == 255 and
            (layer.method == .overlay or layer.method == .replace or layer.method == .asis))
        {
            if (!layer.straight) return c;
            const bitmap = try Bitmap.init(arena, c.bitmap.width, c.bitmap.height);
            for (bitmap.pixels, c.bitmap.pixels) |*dst, src| dst.* = blend.premultiply(src);
            return .{ .bitmap = bitmap, .x = c.x, .y = c.y };
        }
    }
    var bounds: Bounds = .{ .left = origin.x, .top = origin.y };
    for (layers) |layer| {
        if (layer.frame) |f| {
            bounds.left = @min(bounds.left, f.left);
            bounds.top = @min(bounds.top, f.top);
            bounds.right = @max(bounds.right, f.right);
            bounds.bottom = @max(bounds.bottom, f.bottom);
        } else {
            const c = layer.canvas;
            bounds.include(c.x, c.y, c.bitmap.width, c.bitmap.height);
        }
    }
    const width = std.math.cast(u32, bounds.right - bounds.left) orelse return error.InvalidImageSize;
    const height = std.math.cast(u32, bounds.bottom - bounds.top) orelse return error.InvalidImageSize;
    const dst: Canvas = .{ .bitmap = try Bitmap.init(arena, width, height), .x = bounds.left, .y = bounds.top };
    @memset(dst.bitmap.pixels, clear);
    for (layers) |layer| layer.draw(dst);
    return dst;
}

fn intervalHasBind(interval: Bytes) bool {
    var words = std.mem.tokenizeAny(u8, interval, "+, \t");
    while (words.next()) |word| if (is(word, "bind")) return true;
    return false;
}

fn byId(comptime T: type, items: []const T, id: u32) ?usize {
    return std.sort.binarySearch(T, items, id, struct {
        fn order(key: u32, item: T) std.math.Order {
            return std.math.order(key, item.id);
        }
    }.order);
}

// Non-drawing methods are interpreted as overlay on static images.
// Valid insert and base operations have already been handled by Plan.
fn drawMethod(name: Bytes, static: bool) !blend.Method {
    if (is(name, "base")) return .overlay;
    if (static) {
        for ([_]Bytes{ "move", "insert", "start", "stop", "alternativestart", "alternativestop", "parallelstart", "parallelstop" }) |control| {
            if (is(name, control)) return .overlay;
        }
    }
    return blend.parse(name);
}

const Track = struct {
    animation: *const Animation,
    patterns: []const Pattern,
    offset: model.Offset = .{},
    state: State = .normal,

    const State = enum { normal, reserved, drawn };

    fn ascending(t: Track, state: State, background: bool, fallback: bool) bool {
        return t.state == state and t.animation.background == background and (t.animation.ascend orelse fallback);
    }

    // UKADOC defines front-to-back order per file. Paint in the opposite
    // direction. For mixed files, keep descending IDs in their numeric
    // slots and reverse only the ascending slots on the same side of base.
    fn paintOrder(tracks: []Track, state: State, background: bool, fallback: bool) void {
        var lo: usize = 0;
        var hi = tracks.len;
        while (lo < hi) {
            if (!tracks[lo].ascending(state, background, fallback)) {
                lo += 1;
                continue;
            }
            hi -= 1;
            if (!tracks[hi].ascending(state, background, fallback)) continue;
            if (lo == hi) break;
            std.mem.swap(Track, &tracks[lo], &tracks[hi]);
            lo += 1;
        }
    }

    fn inserted(tracks: []Track, target: Bytes) ?*Track {
        const id = numericId(target);
        for (tracks) |*t| {
            const a = t.animation;
            if (!is(a.interval, "bind")) continue;
            if (id) |number| {
                if (a.id == number) return t;
            } else if (a.name) |name| {
                if (std.mem.eql(u8, name, target)) return t;
            }
        }
        return null;
    }
};

const Step = struct {
    pattern: *const Pattern,
    dress: bool,
    offset: model.Offset,
};

const BindOffsets = std.AutoHashMapUnmanaged(u32, model.Offset);

const Plan = struct {
    background: std.ArrayList(Step) = .empty,
    foreground: std.ArrayList(Step) = .empty,
    base: ?Step = null,
    movement: model.Offset = .{},
    ignore_move: bool,

    fn build(budget: *Budget, s: model.Surface, selection: model.Selection, nested: bool, bind_offsets: *BindOffsets) !Plan {
        const arena = budget.allocator();
        // Frames select one pattern per animation. Only static dress groups
        // propagate to referenced parts, even when IDs overlap with the root.
        const Selected = struct { patterns: []const Pattern, offset: model.Offset };
        var frames: std.AutoHashMapUnmanaged(u32, Selected) = .empty;
        if (!nested) {
            for (selection.frames) |frame| {
                const id = frame.pattern orelse {
                    // A wardrobe group can exist only on a referenced part.
                    // Index its offset once for the entire composition.
                    try bind_offsets.put(arena, frame.animation, frame.offset);
                    continue;
                };
                const index = byId(Animation, s.animations, frame.animation) orelse return error.AnimationNotFound;
                const patterns = s.animations[index].patterns;
                const j = byId(Pattern, patterns, id) orelse return error.PatternNotFound;
                try frames.put(arena, frame.animation, .{ .patterns = patterns[j..][0..1], .offset = frame.offset });
            }
        }
        var plan: Plan = .{ .ignore_move = selection.render_policy.ignore_seriko_move };
        if (frames.count() == 0 and selection.binds.len == 0) return plan;
        var tracks: std.ArrayList(Track) = .empty;
        var stop_others = false;
        for (s.animations) |*a| {
            if (intervalHasBind(a.interval)) {
                try budget.spend(selection.binds.len);
                if (std.mem.findScalar(u32, selection.binds, a.id) == null) continue;
            }
            const selected: Selected = if (is(a.interval, "bind")) .{
                .patterns = a.patterns,
                .offset = bind_offsets.get(a.id) orelse .{},
            } else frames.get(a.id) orelse continue;
            const patterns = selected.patterns;
            try budget.spend(patterns.len);
            var stopped = false;
            for (patterns) |p| {
                if (std.mem.eql(u8, p.target, "-1")) stopped = true;
                if (std.mem.eql(u8, p.target, "-2")) stop_others = true;
            }
            if (!stopped) try tracks.append(arena, .{
                .animation = a,
                .patterns = patterns,
                .offset = selected.offset,
            });
        }

        // Reserve inserted groups before drawing, even if the target has
        // a lower ID. A disabled group never participates in either pass.
        for (tracks.items) |*t| {
            if (!is(t.animation.interval, "bind")) {
                if (stop_others) t.state = .drawn;
                continue;
            }
            for (t.patterns) |p| {
                if (is(p.method, "insert")) {
                    // Reservation and expansion each search this list once.
                    try budget.spend(2 * tracks.items.len);
                    if (Track.inserted(tracks.items, p.target)) |other| other.state = .reserved;
                }
            }
        }
        // A component consisting of an insertion cycle has no normal root.
        // Start it at its first remaining track in paint order.
        for ([_]Track.State{ .normal, .reserved }) |state| {
            Track.paintOrder(tracks.items, state, false, s.ascend);
            Track.paintOrder(tracks.items, state, true, s.ascend);
            for (tracks.items) |*t| {
                if (t.state != state) continue;
                try plan.expand(arena, tracks.items, t, t.animation.background, 0, .{}, if (nested) null else budget.left.layout);
            }
        }
        return plan;
    }

    fn expand(self: *Plan, arena: Allocator, tracks: []Track, t: *Track, background: bool, depth: usize, parent: model.Offset, layout: ?*Layout) !void {
        if (t.state == .drawn) return;
        if (depth >= max_depth) return error.SurfaceNestingTooDeep;
        t.state = .drawn;
        const dress = is(t.animation.interval, "bind");
        const offset = try parent.plus(t.offset.x, t.offset.y);
        var pending = layout;
        for (t.patterns) |*p| {
            if (std.mem.eql(u8, p.target, "-2")) continue;
            const move = !dress and is(p.method, "move");
            if (pending) |out| {
                // A bind can begin with control patterns. Record its regions
                // once, at the first participating pattern in paint order.
                try out.add(arena, t.animation.collisions, background, if (move) .{} else offset);
                pending = null;
            }
            if (dress and is(p.method, "insert")) {
                if (Track.inserted(tracks, p.target)) |other|
                    try self.expand(arena, tracks, other, background, depth + 1, offset, layout);
                continue;
            }
            const step: Step = .{ .pattern = p, .dress = dress, .offset = offset };
            if (isBase(p, dress)) {
                self.base = step;
            } else if (move) {
                // An ignored, unrepresentable move must not discard the other layers.
                self.movement = offset.plus(p.x, p.y) catch |err| if (self.ignore_move) .{} else return err;
            } else {
                const list = if (background) &self.background else &self.foreground;
                try list.append(arena, step);
            }
        }
    }
};

const max_depth = 128;

const Composer = struct {
    arena: Allocator,
    budget: *Budget,
    shell: *const model.Shell,
    source: Source,
    selection: model.Selection,
    origin: Origin = .{},
    path: [max_depth]u32 = undefined,
    cycles: usize = 0,
    parts: std.AutoHashMapUnmanaged(u64, Layer) = .empty,
    bind_offsets: BindOffsets = .empty,

    fn render(self: *Composer, id: u32) !Layer {
        // Raw image IDs remain available to every nested pattern and bind.
        if (self.selection.render_policy.defined_only and !self.shell.hasDefinition(id)) return error.SurfaceNotFound;
        // SSP reserves negative coordinates even in inactive animations.
        // Padding individual parts here would enlarge their masks.
        var scan: Scan = .{};
        var surfaces = self.shell.surfaces.valueIterator();
        while (surfaces.next()) |s| {
            if (try scan.first(self.budget, s.elements)) {
                for (s.elements) |e| {
                    self.origin.x = @min(self.origin.x, e.x);
                    self.origin.y = @min(self.origin.y, e.y);
                }
            }
            if (!try scan.first(self.budget, s.animations)) continue;
            for (s.animations) |a| {
                const dress = is(a.interval, "bind");
                try self.budget.spend(a.patterns.len);
                for (a.patterns) |*p| {
                    if (p.x >= self.origin.x and p.y >= self.origin.y) continue;
                    if (isBase(p, dress) or (!dress and is(p.method, "move")) or
                        is(p.target, "-1") or is(p.target, "-2")) continue;
                    self.origin.x = @min(self.origin.x, p.x);
                    self.origin.y = @min(self.origin.y, p.y);
                }
            }
        }
        scan.seen.deinit(self.arena);
        return self.surface(id, false, 0);
    }

    fn surface(self: *Composer, id: u32, asis: bool, depth: usize) anyerror!Layer {
        if (depth == max_depth) return error.SurfaceNestingTooDeep;
        self.path[depth] = id;
        const s = self.shell.surfaces.get(id) orelse return error.SurfaceNotFound;
        // A depth limit alone does not bound branching paths through a cycle.
        if (self.budget.left.visits == 0) return error.RenderLimitExceeded;
        self.budget.left.visits -= 1;
        try self.budget.spend(s.animations.len + s.elements.len);
        const plan = try Plan.build(self.budget, s, self.selection, depth != 0, &self.bind_offsets);
        const layout = if (depth == 0) self.budget.left.layout else null;
        const move: model.Offset = if (plan.ignore_move) .{} else plan.movement;
        if (layout) |out| {
            out.movement = plan.movement;
            out.x = move.x;
            out.y = move.y;
            out.base = s.collisions;
        }
        const origin: Origin = if (depth == 0) self.origin else .{};
        const base_only = plan.background.items.len == 0 and plan.foreground.items.len == 0;
        const raw = try self.rawImage(s, asis);
        const replacement = if (plan.base) |step| try self.part(step, true, depth) else null;
        var frame: Bounds = .{ .left = origin.x, .top = origin.y };
        const base = if (replacement) |layer| blk: {
            if (raw == null and s.elements.len == 0) break :blk layer;
            // Measure the original base without transforming or compositing
            // discarded pixels. The replacement borrows this frame until draw.
            if (raw) |r| frame.include(0, 0, r.canvas.bitmap.width, r.canvas.bitmap.height);
            for (s.elements) |e| {
                const input = try self.source.load(self.source.context, self.budget.parent, e.file, asis or is(e.method, "asis"));
                const size = try image.dimensions(input, e);
                frame.include(e.x, e.y, size.width, size.height);
            }
            var fitted = layer;
            fitted.frame = &frame;
            if (layout) |out| out.base_clip = .{
                .left = frame.left,
                .top = frame.top,
                .right = std.math.lossyCast(i32, frame.right),
                .bottom = std.math.lossyCast(i32, frame.bottom),
            };
            break :blk fitted;
        } else try self.baseImage(s, raw, asis, if (base_only) origin else .{});
        if (layout) |out| {
            if (out.base_clip) |clip| {
                out.base_width = @intCast(@max(0, clip.right));
                out.base_height = @intCast(@max(0, clip.bottom));
            } else if (base) |layer| {
                // Padding to the left/top of logical zero is not part of
                // the base's right/bottom balloon anchor.
                const c = layer.canvas;
                const offset: model.Offset = if (plan.base) |step| step.offset else .{};
                out.base_width = @intCast(@max(0, @as(i64, c.x) - offset.x + c.bitmap.width));
                out.base_height = @intCast(@max(0, @as(i64, c.y) - offset.y + c.bitmap.height));
            }
        }
        if (base_only) {
            const layer = base orelse return error.SurfaceNotFound;
            // Keep an uncomposed part straight: a raw overlay fuses both
            // contributions before rounding, unlike a premultiplied layer.
            if (depth != 0 and replacement == null and layer.straight) return layer;
            return .{ .canvas = try moved(try flatten(self.arena, &.{layer}, origin), move) };
        }

        var layers: std.ArrayList(Layer) = .empty;
        try layers.ensureTotalCapacity(self.arena, plan.background.items.len + 1 + plan.foreground.items.len);
        for (plan.background.items) |step| {
            if (try self.part(step, false, depth)) |layer| layers.appendAssumeCapacity(layer);
        }
        if (base) |layer| layers.appendAssumeCapacity(layer);
        for (plan.foreground.items) |step| {
            if (try self.part(step, false, depth)) |layer| layers.appendAssumeCapacity(layer);
        }
        if (depth != 0 and replacement == null and base != null and base.?.straight and layers.items.len == 1)
            return base.?;
        return .{ .canvas = try moved(try flatten(self.arena, layers.items, origin), move) };
    }

    fn moved(canvas: Canvas, move: model.Offset) !Canvas {
        const origin = try move.plus(canvas.x, canvas.y);
        return .{
            .bitmap = canvas.bitmap,
            .x = origin.x,
            .y = origin.y,
        };
    }

    fn rawImage(self: *Composer, s: model.Surface, asis: bool) !?Layer {
        var raw: ?Layer = null;
        if (s.elements.len == 0 or s.elements[0].id != 0) {
            var buf: [21]u8 = undefined;
            const file = try std.fmt.bufPrint(&buf, "surface{d}.png", .{s.id});
            if (self.source.load(self.source.context, self.budget.parent, file, asis)) |bitmap| {
                raw = .{ .canvas = .{ .bitmap = bitmap }, .straight = true };
            } else |err| {
                if (err != error.FileNotFound) return err;
            }
        }
        return raw;
    }

    fn baseImage(self: *Composer, s: model.Surface, raw: ?Layer, asis: bool, origin: Origin) !?Layer {
        if (s.elements.len == 0) return raw;

        // A lone image at the origin is still a straight source to SSP.
        // Flattening it prematurely changes how the outer overlay rounds.
        const first = s.elements[0];
        const single = raw == null and s.elements.len == 1 and first.x == 0 and first.y == 0 and first.alpha == 255;
        var layers: std.ArrayList(Layer) = .empty;
        if (!single) try layers.ensureTotalCapacity(self.arena, s.elements.len + @as(usize, @intFromBool(raw != null)));
        if (raw) |layer| layers.appendAssumeCapacity(layer);
        for (s.elements) |e| {
            const method = try drawMethod(e.method, true);
            const input = try self.source.load(self.source.context, self.budget.parent, e.file, asis or method == .asis);
            var geometry = e;
            geometry.alpha = 255;
            const bitmap = try image.transform(self.arena, input, geometry);
            if (single) return .{ .canvas = .{ .bitmap = bitmap }, .straight = true };
            layers.appendAssumeCapacity(.{
                .canvas = .{ .bitmap = bitmap, .x = e.x, .y = e.y },
                .method = if (layers.items.len == 0) .replace else method,
                .straight = true,
                .alpha = e.alpha,
            });
        }
        return .{ .canvas = try flatten(self.arena, layers.items, origin) };
    }

    fn part(self: *Composer, step: Step, base: bool, depth: usize) !?Layer {
        const p = step.pattern;
        const method = try drawMethod(p.method, step.dress);
        const id = numericId(p.target) orelse self.shell.names.get(p.target) orelse return error.SurfaceNotFound;
        // Only `base` replaces the owning surface's collision definitions.
        // An overlay's PNG origin never translates animation*.collision.
        if (base) {
            if (self.budget.left.layout) |out| {
                const replacement = self.shell.surfaces.getPtr(id) orelse return error.SurfaceNotFound;
                out.base = replacement.collisions;
                out.base_offset = step.offset;
            }
        }
        if (step.dress and std.mem.findScalar(u32, self.path[0 .. depth + 1], id) != null) {
            self.cycles += 1;
            return null;
        }

        const asis = method == .asis;
        const key = (@as(u64, id) << 1) | @intFromBool(asis);
        var layer = self.parts.get(key) orelse blk: {
            const before = self.cycles;
            const part_image = try self.surface(id, asis, depth + 1);
            // A cut cycle's result depends on its ancestors; don't reuse it
            // from another branch of the dress graph.
            if (before == self.cycles) try self.parts.put(self.arena, key, part_image);
            break :blk part_image;
        };
        // Translate the instance, never the cached part or the shared pattern.
        const delta = if (base) step.offset else try step.offset.plus(p.x, p.y);
        const position = try delta.plus(layer.canvas.x, layer.canvas.y);
        layer.canvas.x = position.x;
        layer.canvas.y = position.y;
        layer.method = method;
        layer.alpha = p.alpha;
        return layer;
    }
};

const red: Pixel = .{ .r = 255, .g = 0, .b = 0, .a = 255 };
const green: Pixel = .{ .r = 0, .g = 255, .b = 0, .a = 255 };
const blue: Pixel = .{ .r = 0, .g = 0, .b = 255, .a = 255 };
const clear: Pixel = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

fn pixels(_: *anyopaque, arena: Allocator, file: Bytes, asis: bool) !Bitmap {
    const colors: []const Pixel = if (std.mem.eql(u8, file, "surface0.png"))
        &.{ red, blue }
    else if (std.mem.eql(u8, file, "surface1.png"))
        &.{green}
    else if (std.mem.eql(u8, file, "surface2.png"))
        &.{if (asis) red else clear}
    else if (std.mem.eql(u8, file, "surface3.png"))
        &.{blue}
    else if (std.mem.eql(u8, file, "surface4.png"))
        &.{red}
    else if (std.mem.eql(u8, file, "surface5.png"))
        return error.CorruptImage
    else if (std.mem.eql(u8, file, "surface7.png"))
        &.{.{ .r = 1, .g = 1, .b = 1, .a = 255 }}
    else if (std.mem.eql(u8, file, "surface8.png"))
        &.{.{ .r = 200, .g = 127, .b = 23, .a = 128 }}
    else if (std.mem.eql(u8, file, "surface9.png"))
        &.{.{ .r = 0, .g = 0, .b = 0, .a = 1 }}
    else if (std.mem.eql(u8, file, "a.png"))
        &.{.{ .r = 24, .g = 64, .b = 150, .a = 28 }}
    else if (std.mem.eql(u8, file, "b.png"))
        &.{.{ .r = 205, .g = 63, .b = 21, .a = 210 }}
    else if (std.mem.eql(u8, file, "source.png"))
        &.{
            .{ .r = 210, .g = 99, .b = 67, .a = 152 },
            .{ .r = 145, .g = 230, .b = 39, .a = 65 },
            .{ .r = 67, .g = 121, .b = 252, .a = 233 },
        }
    else if (std.mem.eql(u8, file, "backdrop.png"))
        &.{.{ .r = 0, .g = 100, .b = 220, .a = 190 }}
    else
        return error.FileNotFound;
    return .{ .pixels = try arena.dupe(Pixel, colors), .width = @intCast(colors.len), .height = 1 };
}

fn snapshot(arena: Allocator, definitions: []const model.Surface, selection: model.Selection) !Canvas {
    var shell: model.Shell = .{};
    for (0..5) |i| {
        const id: u32 = @intCast(i);
        try shell.surfaces.put(arena, id, .{ .id = id });
    }
    for (definitions) |s| {
        try shell.surfaces.put(arena, s.id, s);
        if (s.name) |name| try shell.names.put(arena, name, s.id);
    }
    return compose(arena, &shell, .{ .context = &shell, .load = pixels }, definitions[0].id, selection, .{});
}

test "shared bind offsets translate both the root and nested instance without selecting nested playback" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{
        .{ .id = 0, .animations = &.{
            .{ .id = 2, .interval = "never", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "3", .x = 3 }} },
            .{ .id = 7, .interval = "bind", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "1" }} },
        } },
        .{ .id = 3, .animations = &.{
            .{ .id = 2, .interval = "never", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "1" }} },
            .{ .id = 7, .interval = "bind", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "1" }} },
        } },
    }, .{ .binds = &.{7}, .frames = &.{
        .{ .animation = 2, .pattern = 0 },
        .{ .animation = 7, .pattern = null, .offset = .{ .x = 1 } },
    } });
    try std.testing.expectEqualSlices(Pixel, &.{ red, green, clear, blue, green }, out.bitmap.pixels);
}

test "element zero replaces even a broken PNG; transforms and offsets expand in surface coordinates" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{.{ .id = 5, .elements = &.{
        .{ .id = 0, .method = "overlay", .file = "surface0.png", .scale = .{ .x = "-2", .y = "1" } },
        .{ .id = 1, .method = "overlay", .file = "surface1.png", .x = -1, .y = -1 },
        .{ .id = 2, .method = "base", .file = "surface1.png", .x = 2 },
    } }}, .{});
    try std.testing.expectEqual(-1, out.x);
    try std.testing.expectEqual(-1, out.y);
    try std.testing.expectEqual(4, out.bitmap.width);
    try std.testing.expectEqualSlices(Pixel, &.{ green, clear, clear, clear, clear, blue, red, green }, out.bitmap.pixels);
}

test "first available element supplies missing base, but raw PNG precedes element one when present" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const elements: []const model.Element = &.{.{ .id = 1, .method = "overlayfast", .file = "surface1.png" }};
    const a = try snapshot(pool.allocator(), &.{.{ .id = 6, .elements = elements }}, .{});
    try std.testing.expectEqualSlices(Pixel, &.{green}, a.bitmap.pixels);
    const b = try snapshot(pool.allocator(), &.{.{ .id = 0, .elements = elements }}, .{});
    try std.testing.expectEqualSlices(Pixel, &.{ green, blue }, b.bitmap.pixels);
}

test "export normalizes premultiplied colors once without altering borrowed sources" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    var shell: model.Shell = .{};
    try shell.surfaces.put(arena, 0, .{ .id = 0 });
    const borrowed = struct {
        fn load(ctx: *anyopaque, _: Allocator, _: Bytes, _: bool) !Bitmap {
            const data: *[2]Pixel = @ptrCast(@alignCast(ctx));
            return .{ .width = 2, .height = 1, .pixels = data };
        }
    };
    const faint: Pixel = .{ .r = 11, .g = 22, .b = 33, .a = 1 };
    var data = [_]Pixel{ faint, red };
    const out = try compose(arena, &shell, .{ .context = &data, .load = borrowed.load }, 0, .{}, .{});
    try std.testing.expectEqualSlices(Pixel, &.{ .{ .r = 0, .g = 0, .b = 0, .a = 1 }, red }, out.bitmap.pixels);
    try std.testing.expectEqual(faint, data[0]);
}

test "raw overlays fuse coverage before rounding for both elements and animation parts" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const expected: Pixel = .{ .r = 101, .g = 64, .b = 12, .a = 255 };
    const elem = try snapshot(pool.allocator(), &.{.{ .id = 7, .elements = &.{
        .{ .id = 1, .method = "overlay", .file = "surface8.png" },
    } }}, .{});
    try std.testing.expectEqual(expected, elem.bitmap.at(0, 0).*);
    const frame = try snapshot(pool.allocator(), &.{
        .{ .id = 7, .animations = &.{.{ .id = 0, .interval = "always", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "8" }} }} },
        .{ .id = 8 },
    }, .{ .frames = &.{.{ .animation = 0, .pattern = 0 }} });
    try std.testing.expectEqual(expected, frame.bitmap.at(0, 0).*);
}

test "runonce treats a single origin element as raw but two elements as a composite" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    // First pixel from SSP's synthetic overlay dumps. Even an entirely
    // transparent second element changes the intermediate rounding.
    const direct: Pixel = .{ .r = 200, .g = 62, .b = 23, .a = 215 };
    const composite: Pixel = .{ .r = 199, .g = 61, .b = 22, .a = 215 };
    const defs: []const model.Surface = &.{
        .{ .id = 0, .elements = &.{.{ .id = 0, .method = "base", .file = "a.png" }}, .animations = &.{
            .{ .id = 0, .interval = "runonce", .patterns = &.{
                .{ .id = 0, .method = "overlay", .target = "11" },
                .{ .id = 1, .method = "overlay", .target = "14" },
                .{ .id = 2, .method = "overlay", .target = "13" },
            } },
        } },
        .{ .id = 11, .elements = &.{.{ .id = 0, .method = "overlay", .file = "b.png" }} },
        .{ .id = 14, .elements = &.{.{ .id = 0, .method = "base", .file = "b.png" }} },
        .{ .id = 13, .elements = &.{
            .{ .id = 0, .method = "overlay", .file = "b.png" },
            .{ .id = 1, .method = "overlay", .file = "surface2.png" },
        } },
    };
    for ([_]Pixel{ direct, direct, composite }, 0..) |expected, pattern| {
        const out = try snapshot(pool.allocator(), defs, .{ .frames = &.{.{ .animation = 0, .pattern = @intCast(pattern) }} });
        try std.testing.expectEqual(expected, out.bitmap.at(0, 0).*);
    }
}

test "selected frame uses named asis part and frame alpha, without replaying earlier frames" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{
        .{ .id = 0, .animations = &.{.{ .id = 7, .interval = "sometimes", .patterns = &.{
            .{ .id = 0, .method = "overlay", .target = "1" },
            .{ .id = 3, .method = "asis", .target = "hat", .alpha = 128, .x = 2 },
        } }} },
        .{ .id = 2, .name = "hat" },
    }, .{ .frames = &.{.{ .animation = 7, .pattern = 3 }} });
    try std.testing.expectEqualSlices(Pixel, &.{ red, blue, .{ .r = 255, .g = 0, .b = 0, .a = 128 } }, out.bitmap.pixels);
}

test "enabled bind nests on a frame part, propagates negative origin and ignores circular and ordinary references" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{
        .{ .id = 0, .animations = &.{.{ .id = 8, .interval = "always", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "1", .x = -1 }} }} },
        .{ .id = 1, .animations = &.{
            .{ .id = 7, .interval = "bind", .patterns = &.{
                .{ .id = 0, .method = "add", .target = "0", .x = 2 },
                .{ .id = 1, .method = "add", .target = "3", .x = -1 },
            } },
            .{ .id = 8, .interval = "always", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "4" }} },
        } },
    }, .{ .frames = &.{.{ .animation = 8, .pattern = 0 }}, .binds = &.{7} });
    try std.testing.expectEqual(-2, out.x);
    try std.testing.expectEqualSlices(Pixel, &.{ blue, green, red, blue }, out.bitmap.pixels);
}

test "insert reserves a bind's position once, respects disabled groups, and breaks insert cycles" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const defs: []const model.Surface = &.{.{ .id = 0, .animations = &.{
        .{ .id = 1, .interval = "bind", .patterns = &.{
            .{ .id = 0, .method = "insert", .target = "shirt" },
            .{ .id = 1, .method = "add", .target = "1" },
        } },
        .{ .id = 2, .interval = "bind", .name = "shirt", .patterns = &.{
            .{ .id = 0, .method = "add", .target = "4", .x = 1 },
            .{ .id = 1, .method = "insert", .target = "1" },
            .{ .id = 2, .method = "add", .target = "3" },
            .{ .id = 3, .method = "add", .target = "3", .x = 2 },
        } },
    } }};
    const on = try snapshot(pool.allocator(), defs, .{ .binds = &.{ 1, 2 } });
    try std.testing.expectEqualSlices(Pixel, &.{ green, red, blue }, on.bitmap.pixels);
    const off = try snapshot(pool.allocator(), defs, .{ .binds = &.{1} });
    try std.testing.expectEqualSlices(Pixel, &.{ green, blue }, off.bitmap.pixels);
}

test "scaled elements match SSP export and overlay rounding" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const scale: model.Scale = .{ .x = "1", .y = "1" };
    const standalone = try snapshot(pool.allocator(), &.{.{ .id = 0, .elements = &.{
        .{ .id = 0, .method = "base", .file = "source.png", .scale = scale },
    } }}, .{});
    try std.testing.expectEqual(Pixel{ .r = 125, .g = 129, .b = 158, .a = 150 }, standalone.bitmap.at(0, 0).*);
    const overlay = try snapshot(pool.allocator(), &.{.{ .id = 0, .elements = &.{
        .{ .id = 0, .method = "base", .file = "backdrop.png" },
        .{ .id = 1, .method = "overlay", .file = "source.png", .scale = scale },
    } }}, .{});
    try std.testing.expectEqual(Pixel{ .r = 82, .g = 118, .b = 178, .a = 228 }, overlay.bitmap.at(0, 0).*);
}

test "ordinary base replacement clips to the initial canvas, ignoring XY and preserving rows" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{
        .{ .id = 1, .elements = &.{.{ .id = 1, .method = "overlay", .file = "surface4.png", .y = 1 }}, .animations = &.{
            .{ .id = 1, .interval = "runonce", .patterns = &.{.{ .id = 0, .method = "base", .target = "6", .x = -5, .y = 4 }} },
        } },
        .{ .id = 6, .elements = &.{
            .{ .id = 0, .method = "overlay", .file = "surface0.png" },
            .{ .id = 1, .method = "overlay", .file = "surface3.png", .y = 1 },
            .{ .id = 2, .method = "overlay", .file = "surface4.png", .y = 2 },
        } },
    }, .{ .frames = &.{.{ .animation = 1, .pattern = 0 }} });
    try std.testing.expectEqual(1, out.bitmap.width);
    try std.testing.expectEqual(2, out.bitmap.height);
    try std.testing.expectEqualSlices(Pixel, &.{ red, blue }, out.bitmap.pixels);
}

test "smaller ordinary base preserves original negative bounds with transparent padding" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{.{ .id = 0, .elements = &.{
        .{ .id = 1, .method = "overlay", .file = "surface4.png", .x = -1, .y = -1 },
    }, .animations = &.{
        .{ .id = 1, .interval = "runonce", .patterns = &.{.{ .id = 0, .method = "base", .target = "1" }} },
    } }}, .{ .frames = &.{.{ .animation = 1, .pattern = 0 }} });
    try std.testing.expectEqual(-1, out.x);
    try std.testing.expectEqual(-1, out.y);
    try std.testing.expectEqualSlices(Pixel, &.{ clear, clear, clear, clear, green, clear }, out.bitmap.pixels);
}

test "a foreground extension cannot expose cropped replacement pixels" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{.{ .id = 1, .animations = &.{
        .{ .id = 1, .interval = "runonce", .patterns = &.{.{ .id = 0, .method = "base", .target = "0" }} },
        .{ .id = 2, .interval = "bind", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "4", .x = 2 }} },
    } }}, .{ .frames = &.{.{ .animation = 1, .pattern = 0 }}, .binds = &.{2} });
    try std.testing.expectEqualSlices(Pixel, &.{ red, clear, red }, out.bitmap.pixels);
}

test "ordinary base measures scaled original geometry without allocating discarded transforms" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    var shell: model.Shell = .{};
    try shell.surfaces.put(arena, 1, .{ .id = 1 });
    try shell.surfaces.put(arena, 0, .{ .id = 0, .elements = &.{
        .{ .id = 0, .method = "base", .file = "surface0.png", .scale = .{ .x = "64", .y = "64" } },
    }, .animations = &.{
        .{ .id = 1, .interval = "runonce", .patterns = &.{.{ .id = 0, .method = "base", .target = "1" }} },
    } });
    const source: Source = .{ .context = &shell, .load = pixels };
    const out = try compose(arena, &shell, source, 0, .{ .frames = &.{.{ .animation = 1, .pattern = 0 }} }, .{ .bytes = 24 * 1024 });
    try std.testing.expectEqual(64, out.bitmap.width);
    try std.testing.expectEqual(64, out.bitmap.height);
    try std.testing.expectEqual(green, out.bitmap.at(0, 0).*);
    try std.testing.expectEqual(clear, out.bitmap.at(63, 63).*);
}

test "base frame retains initial geometry and background and foreground z-order" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{.{ .id = 0, .ascend = true, .animations = &.{
        .{ .id = 1, .interval = "bind", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "4", .x = 1 }} },
        .{ .id = 2, .interval = "bind", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "3", .x = 1 }} },
        .{ .id = 3, .interval = "always", .patterns = &.{.{ .id = 0, .method = "base", .target = "1", .x = 8 }} },
        .{ .id = 4, .interval = "bind", .background = true, .patterns = &.{
            .{ .id = 0, .method = "overlay", .target = "4", .x = -1 },
            .{ .id = 1, .method = "overlay", .target = "3" },
        } },
    } }}, .{ .binds = &.{ 1, 2, 4 }, .frames = &.{.{ .animation = 3, .pattern = 0 }} });
    try std.testing.expectEqual(-1, out.x);
    try std.testing.expectEqualSlices(Pixel, &.{ red, green, red }, out.bitmap.pixels);
}

test "-1 removes just this frame; -2 suppresses other frames independent of draw order" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const defs: []const model.Surface = &.{.{ .id = 0, .animations = &.{
        .{ .id = 1, .interval = "always", .patterns = &.{
            .{ .id = 0, .method = "base", .target = "-1" },
            .{ .id = 1, .method = "overlay", .target = "-2" },
        } },
        .{ .id = 2, .interval = "bind+random,5", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "1" }} },
    } }};
    const first = try snapshot(pool.allocator(), defs, .{ .binds = &.{2}, .frames = &.{ .{ .animation = 1, .pattern = 0 }, .{ .animation = 2, .pattern = 0 } } });
    try std.testing.expectEqualSlices(Pixel, &.{ green, blue }, first.bitmap.pixels);
    const second = try snapshot(pool.allocator(), defs, .{ .binds = &.{2}, .frames = &.{ .{ .animation = 1, .pattern = 1 }, .{ .animation = 2, .pattern = 0 } } });
    try std.testing.expectEqualSlices(Pixel, &.{ red, blue }, second.bitmap.pixels);
    const disabled = try snapshot(pool.allocator(), defs, .{ .frames = &.{.{ .animation = 2, .pattern = 0 }} });
    try std.testing.expectEqualSlices(Pixel, &.{ red, blue }, disabled.bitmap.pixels);
}

test "shell-wide negative offsets pad only the exported surface, never the inside of a replace part" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{
        .{ .id = 0, .animations = &.{.{ .id = 9, .interval = "always", .patterns = &.{.{ .id = 0, .method = "replace", .target = "1", .x = 1 }} }} },
        .{ .id = 10, .elements = &.{.{ .id = 1, .method = "overlay", .file = "surface1.png", .x = -1, .y = -1 }} },
    }, .{ .frames = &.{.{ .animation = 9, .pattern = 0 }} });
    try std.testing.expectEqual(-1, out.x);
    try std.testing.expectEqual(-1, out.y);
    try std.testing.expectEqualSlices(Pixel, &.{ clear, clear, clear, clear, red, green }, out.bitmap.pixels);
}

test "inactive pattern offsets reserve space across the shell" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{
        .{ .id = 0 },
        .{ .id = 10, .animations = &.{.{ .id = 0, .interval = "never", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "1", .x = -2, .y = -3 }} }} },
    }, .{});
    try std.testing.expectEqual(-2, out.x);
    try std.testing.expectEqual(-3, out.y);
    try std.testing.expectEqual(4, out.bitmap.width);
    try std.testing.expectEqual(4, out.bitmap.height);
    try std.testing.expectEqual(red, out.bitmap.at(2, 3).*);
    try std.testing.expectEqual(blue, out.bitmap.at(3, 3).*);
    try std.testing.expectEqual(clear, out.bitmap.at(0, 0).*);
}

test "reduce masks the base outside its bounds; later layers still paint there" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{.{ .id = 0, .elements = &.{
        .{ .id = 1, .method = "reduce", .file = "surface1.png", .x = 1 },
        .{ .id = 2, .method = "overlay", .file = "surface1.png", .y = 1 },
    } }}, .{});
    try std.testing.expectEqual(0, out.bitmap.at(0, 0).a);
    try std.testing.expectEqual(blue, out.bitmap.at(1, 0).*);
    try std.testing.expectEqual(green, out.bitmap.at(0, 1).*);
}

test "unknown selected IDs are distinguished from a stopped frame" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const defs: []const model.Surface = &.{.{ .id = 0, .animations = &.{
        .{ .id = 12, .interval = "always", .patterns = &.{.{ .id = 3, .method = "overlay", .target = "-1" }} },
    } }};
    try std.testing.expectError(error.AnimationNotFound, snapshot(pool.allocator(), defs, .{ .frames = &.{.{ .animation = 0, .pattern = 3 }} }));
    try std.testing.expectError(error.PatternNotFound, snapshot(pool.allocator(), defs, .{ .frames = &.{.{ .animation = 12, .pattern = 0 }} }));
}

test "control methods on elements are overlay, not an animation instruction" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{.{ .id = 0, .elements = &.{
        .{ .id = 1, .method = "move", .file = "surface1.png", .x = 1 },
    } }}, .{});
    try std.testing.expectEqualSlices(Pixel, &.{ red, green }, out.bitmap.pixels);
}

test "inactive descending declarations do not override appended ascending binds" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{.{ .id = 0, .animations = &.{
        .{ .id = 0, .interval = "never", .ascend = false, .patterns = &.{.{ .id = 0, .method = "overlay", .target = "4" }} },
        .{ .id = 1, .interval = "bind", .ascend = true, .patterns = &.{.{ .id = 0, .method = "add", .target = "1" }} },
        .{ .id = 2, .interval = "bind", .ascend = true, .patterns = &.{.{ .id = 0, .method = "add", .target = "3" }} },
    } }}, .{ .binds = &.{ 1, 2 } });
    try std.testing.expectEqualSlices(Pixel, &.{ green, blue }, out.bitmap.pixels);
}

test "interleaved declarations retain their own foreground and background sort directions" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{.{ .id = 0, .ascend = true, .animations = &.{
        .{ .id = 1, .interval = "bind", .ascend = true, .patterns = &.{.{ .id = 0, .method = "add", .target = "1" }} },
        .{ .id = 2, .interval = "bind", .ascend = false, .patterns = &.{.{ .id = 0, .method = "add", .target = "3", .x = 1 }} },
        .{ .id = 3, .interval = "bind", .ascend = true, .background = true, .patterns = &.{.{ .id = 0, .method = "add", .target = "1", .x = 2 }} },
        .{ .id = 4, .interval = "bind", .ascend = true, .patterns = &.{.{ .id = 0, .method = "add", .target = "3" }} },
        .{ .id = 5, .interval = "bind", .ascend = false, .patterns = &.{.{ .id = 0, .method = "add", .target = "4", .x = 1 }} },
        .{ .id = 6, .interval = "bind", .ascend = true, .background = true, .patterns = &.{.{ .id = 0, .method = "add", .target = "4", .x = 2 }} },
    } }}, .{ .binds = &.{ 1, 2, 3, 4, 5, 6 } });
    try std.testing.expectEqualSlices(Pixel, &.{ green, red, green }, out.bitmap.pixels);
}

test "ignoring a bind cycle preserves the raw part's fractional opacity" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{
        .{ .id = 0, .animations = &.{.{ .id = 0, .interval = "always", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "9", .x = 2, .alpha = 128 }} }} },
        .{ .id = 9, .animations = &.{.{ .id = 2, .interval = "bind", .patterns = &.{.{ .id = 0, .method = "add", .target = "9" }} }} },
    }, .{ .frames = &.{.{ .animation = 0, .pattern = 0 }}, .binds = &.{2} });
    try std.testing.expectEqual(1, out.bitmap.at(2, 0).a);
}

test "underscored names do not resolve as numeric surface or insert IDs" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{
        .{ .id = 0, .animations = &.{
            .{ .id = 1, .interval = "bind", .patterns = &.{
                .{ .id = 0, .method = "insert", .target = "1_2" },
                .{ .id = 1, .method = "add", .target = "1_2", .x = 1 },
            } },
            .{ .id = 2, .name = "1_2", .interval = "bind", .patterns = &.{.{ .id = 0, .method = "add", .target = "4", .x = 1 }} },
        } },
        .{ .id = 1, .name = "1_2" },
        .{ .id = 12, .elements = &.{.{ .id = 0, .method = "overlay", .file = "surface3.png" }} },
    }, .{ .binds = &.{ 1, 2 } });
    try std.testing.expectEqualSlices(Pixel, &.{ red, green }, out.bitmap.pixels);
}

test "SSP static bind base overlays with offsets while runonce replaces at the origin" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const defs: []const model.Surface = &.{.{ .id = 0, .elements = &.{
        .{ .id = 0, .method = "base", .file = "surface0.png" },
        .{ .id = 1, .method = "overlay", .file = "surface3.png" },
    }, .animations = &.{
        .{ .id = 1, .interval = "bind", .patterns = &.{.{ .id = 0, .method = "base", .target = "1", .x = 1 }} },
        .{ .id = 2, .interval = "bind", .patterns = &.{.{ .id = 0, .method = "base", .target = "2" }} },
        .{ .id = 3, .interval = "runonce", .patterns = &.{.{ .id = 0, .method = "base", .target = "1", .x = 1 }} },
    } }};
    const dressed = try snapshot(pool.allocator(), defs, .{ .binds = &.{ 1, 2 } });
    try std.testing.expectEqualSlices(Pixel, &.{ blue, green }, dressed.bitmap.pixels);
    const ordinary = try snapshot(pool.allocator(), defs, .{ .frames = &.{.{ .animation = 3, .pattern = 0 }} });
    try std.testing.expectEqualSlices(Pixel, &.{ green, clear }, ordinary.bitmap.pixels);
}

test "inactive noninitial bind base and dress move reserve their effective overlay offsets" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const out = try snapshot(pool.allocator(), &.{.{ .id = 0, .animations = &.{
        .{ .id = 0, .interval = "bind", .patterns = &.{
            .{ .id = 0, .method = "base", .target = "4", .x = -1 },
            .{ .id = 1, .method = "base", .target = "1", .x = -2 },
            .{ .id = 2, .method = "move", .target = "3", .y = -3 },
        } },
    } }}, .{});
    try std.testing.expectEqual(-2, out.x);
    try std.testing.expectEqual(-3, out.y);
    try std.testing.expectEqual(red, out.bitmap.at(2, 3).*);
}

test "render budget bounds branching bind cycles independently of nesting depth" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    var shell: model.Shell = .{};
    for ([_]Bytes{ "1", "3", "0" }, [_]u32{ 0, 1, 3 }) |target, id| {
        const patterns = try arena.alloc(Pattern, 2);
        patterns[0] = .{ .id = 0, .method = "add", .target = target };
        patterns[1] = .{ .id = 1, .method = "add", .target = target };
        const animations = try arena.alloc(Animation, 1);
        animations[0] = .{ .id = 1, .interval = "bind", .patterns = patterns };
        try shell.surfaces.put(arena, id, .{ .id = id, .animations = animations });
    }
    const source: Source = .{ .context = &shell, .load = pixels };
    try std.testing.expectError(error.RenderLimitExceeded, compose(arena, &shell, source, 0, .{ .binds = &.{1} }, .{ .visits = 4 }));
}

test "render budget charges transformed pixels and final canvas cumulatively" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    var shell: model.Shell = .{};
    try shell.surfaces.put(arena, 0, .{ .id = 0, .elements = &.{
        .{ .id = 0, .method = "overlay", .file = "surface1.png", .scale = .{ .x = "64", .y = "64" } },
        .{ .id = 1, .method = "overlay", .file = "surface3.png" },
    } });
    const source: Source = .{ .context = &shell, .load = pixels };
    // Either bitmap fits in 24 KiB, but both together need at least 32 KiB.
    try std.testing.expectError(error.RenderLimitExceeded, compose(arena, &shell, source, 0, .{}, .{ .bytes = 24 * 1024 }));
    const out = try compose(arena, &shell, source, 0, .{}, .{ .bytes = 48 * 1024 });
    try std.testing.expectEqual(blue, out.bitmap.at(0, 0).*);
    try std.testing.expectEqual(green, out.bitmap.at(63, 63).*);
}

test "padding scan charges shared range definitions only once" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    var shell: model.Shell = .{};
    try shell.surfaces.put(arena, 0, .{ .id = 0 });
    const shared: model.Surface = .{
        .id = 1,
        .elements = &.{.{ .id = 1, .method = "overlay", .file = "surface1.png", .x = -2 }},
        .animations = &.{.{ .id = 1, .interval = "never", .patterns = &.{.{ .id = 0, .method = "overlay", .target = "1", .y = -1 }} }},
    };
    for (1..100) |i| {
        var s = shared;
        s.id = @intCast(i);
        try shell.surfaces.put(arena, s.id, s);
    }
    const source: Source = .{ .context = &shell, .load = pixels };
    const out = try compose(arena, &shell, source, 0, .{}, .{ .work = 16 });
    try std.testing.expectEqual(red, out.bitmap.at(2, 1).*);
}

test "impossible expansion returns an error before allocating the canvas" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    try std.testing.expectError(error.InvalidImageSize, snapshot(pool.allocator(), &.{.{ .id = 0, .elements = &.{
        .{ .id = 1, .method = "overlay", .file = "surface1.png", .x = std.math.minInt(i32) },
        .{ .id = 2, .method = "overlay", .file = "surface3.png", .x = std.math.maxInt(i32) },
    } }}, .{}));
}
