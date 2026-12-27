const std = @import("std");
const Bytes = []const u8;

pub const Pixel = extern struct { r: u8, g: u8, b: u8, a: u8 };
pub const Bitmap = struct {
    pub const max_dimension = 32768;

    width: u32,
    height: u32,
    pixels: []Pixel,
    pub fn at(self: Bitmap, x: u32, y: u32) *Pixel {
        return &self.pixels[@as(usize, y) * self.width + x];
    }
    pub fn init(allocator: std.mem.Allocator, w: u32, h: u32) !Bitmap {
        if (w == 0 or h == 0 or w > max_dimension or h > max_dimension or @as(u64, w) * h > 64 * 1024 * 1024) return error.InvalidImageSize;
        return .{ .width = w, .height = h, .pixels = try allocator.alloc(Pixel, @as(usize, w) * h) };
    }
};
pub const Alpha = enum { key, self, full };
pub const File = struct { name: Bytes, text: Bytes };
pub const Clip = struct { left: i32, top: i32, right: i32, bottom: i32 };
pub const Scale = struct { x: Bytes, y: Bytes };
pub const Element = struct {
    id: u32,
    method: Bytes,
    file: Bytes,
    x: i32 = 0,
    y: i32 = 0,
    alpha: u8 = 255,
    clip: ?Clip = null,
    scale: ?Scale = null,
    source: ?Bytes = null,
};
pub const Pattern = struct {
    id: u32,
    method: Bytes,
    target: Bytes,
    x: i32 = 0,
    y: i32 = 0,
    alpha: u8 = 255,
    wait_min_ms: u32 = 0,
    wait_max_ms: u32 = 0,
    scale: ?Scale = null,
};
pub const Collision = struct {
    id: u32,
    name: Bytes,
    order: Order = .none,
    shape: Shape,

    pub const Order = enum { none, ascend, descend };
    pub const Point = struct { x: i32, y: i32 };
    pub const Mask = struct {
        file: Bytes,
        rgb: [3]u8,
        inverted: bool,
        bitmap: ?Bitmap = null,
    };
    pub const Shape = union(enum) {
        rect: Clip,
        ellipse: Clip,
        circle: struct { center: Point, radius: i32 },
        polygon: []const Point,
        region: *Mask,
    };
};
pub const CollisionOption = struct {
    scope: u32,
    id: u32,
    kind: enum { nodrag, nocontextmenu },
};
pub const Animation = struct {
    id: u32,
    interval: Bytes,
    name: ?Bytes = null,
    background: bool = false,
    ascend: ?bool = null,
    patterns: []const Pattern = &.{},
    collisions: []const Collision = &.{},
};
pub const BalloonOffset = struct {
    pub const Direction = enum { any, left, right, center, bottom };
    pub const Value = error{InvalidBalloonOffset}!i32;

    scope: ?u32,
    axis: enum { x, y },
    direction: Direction,
    // Report bad metadata only if this coordinate is used for placement.
    value: Value,
};
pub const Surface = struct {
    id: u32,
    /// False for a numbered PNG without a matching surfaces.txt block.
    defined: bool = false,
    name: ?Bytes = null,
    elements: []const Element = &.{},
    animations: []const Animation = &.{},
    balloon_offsets: []const BalloonOffset = &.{},
    base_x: ?i32 = null,
    base_y: ?i32 = null,
    collisions: []const Collision = &.{},
    ascend: bool = false,
};
pub const Shell = struct {
    pointer: @import("pointer.zig").Metadata = .{},
    surfaces: std.AutoHashMapUnmanaged(u32, Surface) = .empty,
    names: std.StringHashMapUnmanaged(u32) = .empty,
    collision_options: std.array_hash_map.Auto(CollisionOption, Bytes) = .empty,
    aliases: []const Alias = &.{},

    pub const Alias = struct { scope: u32, name: Bytes, candidates: Bytes };

    pub fn hasDefinition(self: *const Shell, id: u32) bool {
        const pose = self.surfaces.getPtr(id) orelse return false;
        return pose.defined;
    }
};
pub const Offset = struct {
    x: i32 = 0,
    y: i32 = 0,

    pub fn plus(self: Offset, x: i32, y: i32) !Offset {
        return .{
            .x = std.math.add(i32, self.x, x) catch return error.InvalidImageSize,
            .y = std.math.add(i32, self.y, y) catch return error.InvalidImageSize,
        };
    }
};

pub const Frame = struct {
    animation: u32,
    // A static bind has an offset but no playback cursor; it draws all patterns.
    pattern: ?u32,
    offset: Offset = .{},
};
pub const RenderPolicy = struct {
    defined_only: bool = false,
    ignore_seriko_move: bool = false,
};
pub const Selection = struct {
    render_policy: RenderPolicy = .{},
    frames: []const Frame = &.{},
    binds: []const u32 = &.{},
    unbinds: []const u32 = &.{},
    scope: u32 = 0,
    defaults: bool = true,
};
pub const Canvas = struct { bitmap: Bitmap, x: i32 = 0, y: i32 = 0 };
