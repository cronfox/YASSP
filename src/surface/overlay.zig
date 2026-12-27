//! Diagnostic ink is a display layer. Neither the source pixels nor the
//! collision hit mask may acquire opacity from a label or an outline.
const std = @import("std");
const t = @import("../live_types.zig");
const sm = @import("model.zig");
const collision = @import("collision.zig");
const Metadata = @import("../surface.zig").Metadata;
const Face = @import("../balloon/font.zig").Face;
const font_model = @import("../balloon/model.zig");
const paint = @import("../balloon/paint.zig");
const fitSpan = @import("../balloon/flow.zig").fitSpan;
const Allocator = std.mem.Allocator;

pub const Options = struct {
    mode: t.CollisionMode,
    selecting: bool,
    rect: ?sm.Clip,
    flip_x: bool = false,
    flip_y: bool = false,
};

const outline: sm.Pixel = .{ .r = 255, .g = 56, .b = 68, .a = 255 };
const selected: sm.Pixel = .{ .r = 22, .g = 165, .b = 255, .a = 255 };

const Axis = struct {
    origin: i32,
    logical: u32,
    size: u32,
    flip: bool,
    shift: i64 = 0,

    // The first display pixel whose floor-mapped hit reaches this edge.
    fn edge(self: Axis, value: i32) u32 {
        const offset: u32 = @intCast(@as(i64, value) - self.origin);
        const boundary = (offset * self.size + self.logical - 1) / self.logical;
        return if (self.flip) self.size - boundary else boundary;
    }

    fn local(self: Axis, display: u32) i32 {
        const pixel = if (self.flip) self.size - 1 - display else display;
        return std.math.lossyCast(i32, @as(i64, self.origin) + (pixel * self.logical / self.size) - self.shift);
    }

    fn project(self: Axis, value: i32, start: u32, end: u32) i64 {
        const n = (@as(i64, value) + self.shift - self.origin) * self.size;
        const edge_pos = -@divFloor(-n, self.logical);
        const exclusive_end = if (self.flip) self.size - start else end;
        const pixel = if (edge_pos == exclusive_end) edge_pos - 1 else edge_pos;
        return if (self.flip) @as(i64, self.size) - 1 - pixel else pixel;
    }
};

const Box = struct { left: u32, top: u32, right: u32, bottom: u32 };

const Painter = struct {
    dst: sm.Bitmap,
    x: Axis,
    y: Axis,

    fn project(self: Painter, b: sm.Clip) ?Box {
        const box: Box = .{
            .left = self.x.edge(if (self.x.flip) b.right else b.left),
            .top = self.y.edge(if (self.y.flip) b.bottom else b.top),
            .right = self.x.edge(if (self.x.flip) b.left else b.right),
            .bottom = self.y.edge(if (self.y.flip) b.top else b.bottom),
        };
        return if (box.left < box.right and box.top < box.bottom) box else null;
    }

    fn rectangle(self: Painter, b: Box, color: sm.Pixel) void {
        for (b.top..b.bottom) |y| {
            const start = y * self.dst.width + b.left;
            const row = self.dst.pixels[start..][0 .. b.right - b.left];
            if (y == b.top or y == b.bottom - 1) {
                @memset(row, color);
            } else {
                row[0] = color;
                row[row.len - 1] = color;
            }
        }
    }

    // Polygon coordinates can be arbitrarily far outside the bitmap. Walk
    // only the visible interval on the edge's dominant axis.
    fn line(self: Painter, b: Box, p: sm.Collision.Point, q: sm.Collision.Point) void {
        const x0 = self.x.project(p.x, b.left, b.right);
        const y0 = self.y.project(p.y, b.top, b.bottom);
        const dx = self.x.project(q.x, b.left, b.right) - x0;
        const dy = self.y.project(q.y, b.top, b.bottom) - y0;
        const vertical = @abs(dy) > @abs(dx);
        const start = if (vertical) y0 else x0;
        const span = if (vertical) dy else dx;
        const cross = if (vertical) dx else dy;
        const lo = if (vertical) b.top else b.left;
        const hi = if (vertical) b.bottom else b.right;
        var i = @max(lo, @min(start, start + span));
        const end = @min(hi, @max(start, start + span) + 1);
        while (i < end) : (i += 1) {
            const distance: i64 = if (span == 0) 0 else @intCast(@divTrunc(@as(i128, i - start) * cross, span));
            const x = if (vertical) x0 + distance else i;
            const y = if (vertical) i else y0 + distance;
            if (x >= b.left and x < b.right and y >= b.top and y < b.bottom)
                self.dst.at(@intCast(x), @intCast(y)).* = outline;
        }
    }

    fn contour(self: Painter, b: Box, shape: sm.Collision.Shape) void {
        switch (shape) {
            .rect => return self.rectangle(b, outline),
            .polygon => |vertices| {
                var prev = vertices[vertices.len - 1];
                for (vertices) |v| {
                    self.line(b, prev, v);
                    prev = v;
                }
                return;
            },
            .region, .ellipse, .circle => {},
        }
        // Find transitions on both axes in one pass, including mask holes.
        var above: [32768]bool = undefined; // Bitmap.init's dimension limit
        @memset(above[b.left..b.right], false);
        var y = b.top;
        while (y < b.bottom) : (y += 1) {
            const local_y = self.y.local(y);
            var left = false;
            var x = b.left;
            while (x < b.right) : (x += 1) {
                const inside = collision.contains(shape, self.x.local(x), local_y);
                if (inside != left) self.dst.at(if (inside) x else x - 1, y).* = outline;
                if (inside != above[x]) self.dst.at(x, if (inside) y else y - 1).* = outline;
                if (inside and (x + 1 == b.right or y + 1 == b.bottom)) self.dst.at(x, y).* = outline;
                left = inside;
                above[x] = inside;
            }
        }
    }
};

pub fn draw(gpa: Allocator, dst: sm.Bitmap, source: sm.Bitmap, meta: *const Metadata, options: Options) !void {
    if (options.selecting) {
        for (dst.pixels, source.pixels) |*d, s| d.* = if (s.a == 0) .{ .r = 90, .g = 102, .b = 122, .a = 96 } else s;
    } else @memcpy(dst.pixels, source.pixels);
    var painter: Painter = .{
        .dst = dst,
        .x = .{ .origin = meta.left, .logical = meta.width, .size = dst.width, .flip = options.flip_x },
        .y = .{ .origin = meta.top, .logical = meta.height, .size = dst.height, .flip = options.flip_y },
    };
    const clip = collision.canvasBounds(meta.left, meta.top, meta.width, meta.height);
    if (options.mode != .off) {
        const font: font_model.Font = .{
            .name = if (@import("builtin").os.tag == .windows) "Yu Gothic UI,Meiryo,Microsoft YaHei UI,Segoe UI" else "sans-serif",
            .height = @intCast(std.math.clamp(12 * dst.height / meta.height, 9, 48)),
            .color = .{ .r = 255, .g = 255, .b = 255 },
            .shadow = .{},
            .shadow_style = .outline,
        };
        var face: ?Face = null;
        defer if (face) |*f| f.deinit();
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        var regions = collision.Regions.init(&meta.layout, clip);
        while (regions.next(null)) |item| {
            const b = painter.project(item.box) orelse continue;
            painter.x.shift = @as(i64, meta.layout.x) + item.offset.x;
            painter.y.shift = @as(i64, meta.layout.y) + item.offset.y;
            painter.contour(b, item.region.shape);
            if (options.mode != .names) continue;
            if (face == null) face = try Face.init(gpa, font);
            const f = &face.?;
            const name = try fitSpan(f, item.region.name, dst.width, false);
            const x = @min(b.left + 2, dst.width -| try f.measure(name));
            const y = @min(b.top + 1, dst.height -| f.line_height);
            _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            const mask = try f.paint(scratch.allocator(), name);
            paint.text(dst, mask, .{ .x = @intCast(x), .y = @intCast(y) }, .{ .left = 0, .top = 0, .right = @intCast(dst.width), .bottom = @intCast(dst.height) }, font);
        }
    }
    if (options.rect) |rect| {
        const b = painter.project(collision.intersect(rect, clip) orelse return) orelse return;
        painter.rectangle(b, selected);
    }
}
