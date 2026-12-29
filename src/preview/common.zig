//! Preview and resident-window policy. Native adapters supply coordinates in
//! their own window units and own the destination bitmap and input region.
const std = @import("std");
const model = @import("../surface/model.zig");
const t = @import("../live_types.zig");

pub fn announce(io: std.Io, stream: ?std.Io.File, mode: []const u8, backend: []const u8, size: Size) void {
    const file = stream orelse return;
    var buf: [96]u8 = undefined;
    const status = std.fmt.bufPrint(&buf, "{s}: {s} {d}x{d}\n", .{ mode, backend, size.w, size.h }) catch return;
    file.writeStreamingAll(io, status) catch {};
}

pub const Size = struct {
    w: u32,
    h: u32,

    pub fn from(image: model.Bitmap) Size {
        return .{ .w = image.width, .h = image.height };
    }

    fn zoom(self: Size, quarters: u32) ?Size {
        const w = @max(1, (self.w * quarters + 2) / 4);
        const h = @max(1, (self.h * quarters + 2) / 4);
        if (w > 32768 or h > 32768 or @as(u64, w) * h > 64 * 1024 * 1024) return null;
        return .{ .w = w, .h = h };
    }
};

pub const Zoom = struct {
    pub const Action = union(enum) { steps: i32, reset };
    quarters: i32 = 4,

    pub fn key(code: usize) ?Action {
        return switch (code) {
            '+', '=' => .{ .steps = 1 },
            '-' => .{ .steps = -1 },
            '0' => .reset,
            else => null,
        };
    }

    pub fn resize(self: *Zoom, native: Size, action: Action) ?Size {
        var next = switch (action) {
            .steps => |steps| std.math.clamp(self.quarters +| steps, 1, 16),
            .reset => @as(i32, 4),
        };
        // A burst may cross the allocation limit. Present only the last
        // legal step, and don't resize when already at the limit.
        while (next != self.quarters) : (next -= 1) {
            const size = native.zoom(@intCast(next)) orelse continue;
            self.quarters = next;
            return size;
        }
        return null;
    }
};

pub const Point = extern struct { x: i32, y: i32 };
pub const Rect = extern struct {
    x: i32,
    y: i32,
    w: i32,
    h: i32,

    pub fn center(self: Rect) Point {
        return .{ .x = self.x + @divFloor(self.w, 2), .y = self.y + @divFloor(self.h, 2) };
    }

    pub fn place(self: Rect, anchor: Point, size: Size) Point {
        return self.fit(.{
            .x = anchor.x - @as(i32, @intCast(size.w / 2)),
            .y = anchor.y - @as(i32, @intCast(size.h / 2)),
        }, size);
    }

    pub fn fit(self: Rect, pos: Point, size: Size) Point {
        // On oversized axes, keep the entire work area inside the window.
        const right = self.x + self.w - @as(i32, @intCast(size.w));
        const bottom = self.y + self.h - @as(i32, @intCast(size.h));
        return .{
            .x = std.math.clamp(pos.x, @min(self.x, right), @max(self.x, right)),
            .y = std.math.clamp(pos.y, @min(self.y, bottom), @max(self.y, bottom)),
        };
    }
};

pub const Press = enum {
    click,
    draggable,
    double,

    pub fn from(kind: @FieldType(t.Input, "kind"), update: *const t.Update) Press {
        if (kind == .double_click and !update.keep_release) return .double;
        return if (update.draggable) .draggable else .click;
    }
};

// Capture stays native. The drag threshold uses the same coordinate system
// as the initial press (client coordinates on GTK, screen on Windows).
pub const Buttons = struct {
    down: u8 = 0,
    doubles: u8 = 0,
    anchor: ?t.Point = null,
    dragging: bool = false,
    last_drag: bool = false,

    // A second grab at the same spot on a moved bitmap can be reported
    // as a double click. A drag isn't the first click of such a pair.
    pub fn acceptsDouble(self: Buttons, button: u8) bool {
        return button != 0 or !self.last_drag;
    }

    fn mask(button: u8) u8 {
        return @as(u8, 1) << @intCast(button);
    }

    pub fn press(self: *Buttons, button: u8, point: t.Point, action: Press) void {
        const bit = mask(button);
        self.down |= bit;
        if (action == .double) self.doubles |= bit else self.doubles &= ~bit;
        if (button == 0) {
            self.anchor = if (action == .draggable) point else null;
            self.dragging = false;
            self.last_drag = false;
        }
    }

    pub fn move(self: *Buttons, point: t.Point) bool {
        const p = self.anchor orelse return false;
        if (self.dragging or (@abs(point.x - p.x) < 4 and @abs(point.y - p.y) < 4)) return false;
        self.dragging = true;
        return true;
    }

    pub fn release(self: *Buttons, button: u8, point: t.Point) ?t.Input {
        const bit = mask(button);
        if (self.down & bit == 0) return null;
        self.down &= ~bit;
        if (button == 0) {
            self.anchor = null;
            if (self.dragging) {
                self.dragging = false;
                self.last_drag = true;
                return .{ .kind = .drag_end, .point = point };
            }
        }
        if (self.doubles & bit != 0) {
            self.doubles &= ~bit;
            return null;
        }
        return .{ .kind = .up, .button = button, .point = point };
    }
};

test "slider re-press keeps one release without changing another button's double click" {
    var buttons: Buttons = .{};
    buttons.press(1, .{}, .from(.double_click, &.{}));
    buttons.press(0, .{}, .from(.double_click, &.{ .keep_release = true }));
    try std.testing.expect(!buttons.move(.{ .x = -90 }));
    try std.testing.expect(buttons.release(1, .{}) == null);
    const up = buttons.release(0, .{ .x = -90 }) orelse return error.MissingRelease;
    try std.testing.expectEqual(.up, up.kind);
    try std.testing.expectEqual(-90, up.point.x);
    try std.testing.expect(buttons.release(0, .{}) == null);
}

// Cairo ARGB32 and a little-endian BGRA DIB both consume these words.
fn argb(p: model.Pixel) u32 {
    if (p.a == 0) return 0;
    const a: u32 = p.a;
    const r = (p.r * a + 127) / 255;
    const g = (p.g * a + 127) / 255;
    const b = (p.b * a + 127) / 255;
    return (a << 24) | (r << 16) | (g << 8) | b;
}

// Both native ARGB output and unmarked RGBA input include faint edges.
pub const Runs = AlphaRuns(u32);
pub const InputRuns = AlphaRuns(model.Pixel);

fn AlphaRuns(comptime Pixel: type) type {
    return struct {
        pixels: []const Pixel,
        width: u32,
        x: u32 = 0,
        y: i32 = 0,

        fn visible(p: Pixel) bool {
            return if (Pixel == u32) p >> 24 != 0 else p.a != 0;
        }

        pub fn next(self: *@This()) ?Rect {
            while (self.pixels.len != 0) {
                const row = self.pixels[0..self.width];
                while (self.x < self.width and !visible(row[self.x])) self.x += 1;
                if (self.x < self.width) {
                    const start = self.x;
                    self.x += 1;
                    while (self.x < self.width and visible(row[self.x])) self.x += 1;
                    return .{ .x = @intCast(start), .y = self.y, .w = @intCast(self.x - start), .h = 1 };
                }
                self.pixels = self.pixels[self.width..];
                self.x = 0;
                self.y += 1;
            }
            return null;
        }
    };
}

// Both previews use the center of a destination pixel. GTK historically
// truncates the step to 16.16 first, whereas Win32 keeps the exact ratio.
// This matters at ties (e.g. the middle pixel when scaling 2 to 3).
pub fn View(comptime sampling: enum { fixed16, exact }) type {
    return struct {
        const Self = @This();
        image: model.Bitmap,
        size: Size,

        const Axis = struct {
            step: u32,
            units: u32,

            fn init(source: u32, extent: u32) Axis {
                return switch (sampling) {
                    .fixed16 => .{ .step = (source << 16) / extent, .units = 1 << 16 },
                    .exact => .{ .step = source, .units = extent },
                };
            }

            fn sample(self: Axis, pos: u32) u32 {
                return (self.step / 2 + pos * self.step) / self.units;
            }
        };

        fn coordinate(pos: i32, extent: u32, source: u32) i32 {
            if (pos < 0 or source == extent) return pos;
            if (pos >= extent) return @intCast(source);
            return @intCast(Axis.init(source, extent).sample(@intCast(pos)));
        }

        pub fn pixel(self: Self, point: t.Point) t.Point {
            return .{
                .x = coordinate(point.x, self.size.w, self.image.width),
                .y = coordinate(point.y, self.size.h, self.image.height),
            };
        }

        pub fn hit(self: Self, point: t.Point) bool {
            const p = self.pixel(point);
            if (p.x < 0 or p.y < 0 or p.x >= self.image.width or p.y >= self.image.height) return false;
            return self.image.at(@intCast(p.x), @intCast(p.y)).a != 0;
        }

        // Compare against the last native backing store before overwriting it.
        // The region depends only on zero vs nonzero alpha, not color or opacity.
        // Scaled previews and separate diagnostic masks rebuild their own runs.
        pub fn sameShape(self: Self, previous: Size, pixels: []const u32) bool {
            if (!std.meta.eql(previous, self.size) or !std.meta.eql(self.size, Size.from(self.image))) return false;
            for (pixels, self.image.pixels) |old, new| {
                if ((old >> 24 == 0) != (new.a == 0)) return false;
            }
            return true;
        }

        pub fn paint(self: Self, pixels: []u32) Runs {
            const image = self.image;
            const w = self.size.w;
            const h = self.size.h;
            if (w == image.width and h == image.height) {
                for (pixels, image.pixels) |*dst, src| dst.* = argb(src);
            } else {
                const horizontal = Axis.init(image.width, w);
                const vertical = Axis.init(image.height, h);
                for (0..h) |y| {
                    const start = vertical.sample(@intCast(y)) * image.width;
                    const src = image.pixels[start..][0..image.width];
                    const dst = pixels[y * w ..][0..w];
                    for (dst, 0..) |*p, x| p.* = argb(src[horizontal.sample(@intCast(x))]);
                }
            }
            return .{ .pixels = pixels, .width = w };
        }
    };
}

test "zoom retains a dragged center across odd and even sizes" {
    const area: Rect = .{ .x = 0, .y = 0, .w = 1280, .h = 800 };
    const original: Rect = .{ .x = 311, .y = 149, .w = 187, .h = 448 };
    const zoomed = area.place(original.center(), .{ .w = 234, .h = 560 });
    try std.testing.expectEqual(Point{ .x = 287, .y = 93 }, zoomed);
    const enlarged: Rect = .{ .x = zoomed.x, .y = zoomed.y, .w = 234, .h = 560 };
    try std.testing.expectEqual(Point{ .x = 311, .y = 149 }, area.place(enlarged.center(), .{ .w = 187, .h = 448 }));
    try std.testing.expectEqual(Point{ .x = 311, .y = 352 }, area.place(.{ .x = 404, .y = 800 }, .{ .w = 187, .h = 448 }));
}

test "zoom preserves tiny surfaces and refuses impractically large buffers" {
    const native: Size = .{ .w = 1, .h = 7 };
    try std.testing.expectEqual(Size{ .w = 1, .h = 2 }, native.zoom(1).?);
    try std.testing.expectEqual(Size{ .w = 1, .h = 9 }, native.zoom(5).?);
    const wide: Size = .{ .w = 32000, .h = 64 };
    const large: Size = .{ .w = 8192, .h = 8192 };
    try std.testing.expect(wide.zoom(5) == null);
    try std.testing.expect(large.zoom(5) == null);
    try std.testing.expectEqual(large, large.zoom(4).?);
}

test "zoom preserves thin surfaces and refuses a DIB above the surface pixel budget" {
    const thin = Size{ .w = 1, .h = 40 };
    try std.testing.expectEqual(Size{ .w = 1, .h = 10 }, thin.zoom(1).?);
    const regular = Size{ .w = 8, .h = 12 };
    try std.testing.expectEqual(Size{ .w = 10, .h = 15 }, regular.zoom(5).?);
    const large = Size{ .w = 8192, .h = 8192 };
    var zoom: Zoom = .{};
    try std.testing.expect(zoom.resize(large, .{ .steps = 1 }) == null);
    try std.testing.expectEqual(4, zoom.quarters);
    zoom.quarters = 1;
    try std.testing.expectEqual(thin, zoom.resize(thin, .reset).?);
    try std.testing.expectEqual(4, zoom.quarters);
}

test "layered DIB is top-down premultiplied BGRA with zero RGB in transparent holes" {
    var pixels = [_]model.Pixel{
        .{ .r = 255, .g = 127, .b = 31, .a = 128 },
        .{ .r = 255, .g = 255, .b = 255, .a = 0 },
        .{ .r = 0, .g = 1, .b = 2, .a = 255 },
        .{ .r = 255, .g = 0, .b = 0, .a = 255 },
    };
    const image = model.Bitmap{ .width = 2, .height = 2, .pixels = &pixels };
    var dib: [4]u32 = undefined;
    const view: View(.exact) = .{ .image = image, .size = Size.from(image) };
    _ = view.paint(&dib);
    try std.testing.expectEqualSlices(u32, &.{ 0x80804010, 0, 0xff000102, 0xffff0000 }, &dib);
    try std.testing.expectEqual(255, pixels[0].r);
}

test "native shapes ignore color changes but not faint holes, resizes or zoom" {
    var pixels: [4]model.Pixel = @splat(.{ .r = 255, .g = 0, .b = 0, .a = 1 });
    pixels[2].a = 0;
    const view: View(.exact) = .{ .image = .{ .width = 2, .height = 2, .pixels = &pixels }, .size = .{ .w = 2, .h = 2 } };
    const previous = [_]u32{ 0xff00ff00, 0xff0000ff, 0, 0x01000000 };
    try std.testing.expect(view.sameShape(view.size, &previous));
    try std.testing.expect(!view.sameShape(.{ .w = 1, .h = 4 }, &previous));
    const scaled: View(.fixed16) = .{ .image = view.image, .size = .{ .w = 4, .h = 1 } };
    try std.testing.expect(!scaled.sameShape(scaled.size, &previous));
    pixels[2].a = 1;
    try std.testing.expect(!view.sameShape(view.size, &previous));
    pixels[2].a = 0;
    pixels[3].a = 0;
    try std.testing.expect(!view.sameShape(view.size, &previous));
}

test "zoomed input excludes transparent holes and includes faint pixels at both edges" {
    var pixels: [6]model.Pixel = @splat(.{ .r = 255, .g = 0, .b = 0, .a = 0 });
    pixels[0].a = 1;
    pixels[2].a = 255;
    pixels[4].a = 128;
    const view: View(.fixed16) = .{ .image = .{ .width = 3, .height = 2, .pixels = &pixels }, .size = .{ .w = 6, .h = 4 } };
    try std.testing.expect(!view.hit(.{ .x = -1, .y = 0 }));
    try std.testing.expect(!view.hit(.{ .x = 6, .y = 0 }));
    try std.testing.expect(!view.hit(.{ .x = 0, .y = 4 }));
    var dst: [24]u32 = undefined;
    var runs = view.paint(&dst);
    for (0..2) |y| {
        try std.testing.expectEqual(Rect{ .x = 0, .y = @intCast(y), .w = 2, .h = 1 }, runs.next().?);
        try std.testing.expectEqual(Rect{ .x = 4, .y = @intCast(y), .w = 2, .h = 1 }, runs.next().?);
    }
    for (2..4) |y| try std.testing.expectEqual(Rect{ .x = 2, .y = @intCast(y), .w = 2, .h = 1 }, runs.next().?);
    try std.testing.expect(runs.next() == null);
}
