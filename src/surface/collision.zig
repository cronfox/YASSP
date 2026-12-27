const std = @import("std");
const model = @import("model.zig");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Collision = model.Collision;
const is = std.ascii.eqlIgnoreCase;

/// An append may replace a collision without changing its declaration slot.
/// Keep the index in parse scratch; only the final records are retained.
pub const Draft = struct {
    slots: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    items: std.ArrayList(Collision) = .empty,

    pub fn add(self: *Draft, arena: Allocator, temp: Allocator, key: Bytes, value: Bytes, order: Collision.Order) !void {
        const suffix = std.mem.cutPrefix(u8, key, "collision") orelse return;
        const extended = std.mem.cutPrefix(u8, suffix, "ex");
        const id = number(u32, extended orelse suffix) orelse return;
        var region = try parse(arena, id, extended != null, value) orelse return;
        region.order = order;
        const slot = try self.slots.getOrPut(temp, id);
        if (slot.found_existing) {
            self.items.items[slot.value_ptr.*] = region;
        } else {
            slot.value_ptr.* = self.items.items.len;
            try self.items.append(arena, region);
        }
    }

    pub fn finish(self: *Draft) []const Collision {
        var rest = self.items.items;
        // Each surfaces*.txt has its own descript settings. In mixed
        // histories, keep runs with different policies in file order.
        while (rest.len != 0) {
            const order = rest[0].order;
            var end: usize = 1;
            while (end < rest.len and rest[end].order == order) end += 1;
            if (order != .none) std.mem.sortUnstable(Collision, rest[0..end], order, before);
            rest = rest[end..];
        }
        return self.items.items;
    }

    fn before(order: Collision.Order, lhs: Collision, rhs: Collision) bool {
        return if (order == .ascend) lhs.id < rhs.id else lhs.id > rhs.id;
    }
};

fn number(comptime T: type, field: Bytes) ?T {
    if (std.mem.findScalar(u8, field, '_') != null) return null;
    return std.fmt.parseInt(T, field, 10) catch null;
}

const Fields = struct {
    rest: Bytes,

    fn next(self: *Fields) Bytes {
        const token, const tail = std.mem.cutScalar(u8, self.rest, ',') orelse .{ self.rest, "" };
        self.rest = tail;
        return std.mem.trim(u8, token, " \t");
    }

    fn point(self: *Fields) ?Collision.Point {
        const x = number(i32, self.next()) orelse return null;
        const y = number(i32, self.next()) orelse return null;
        return .{ .x = x, .y = y };
    }
};

fn parse(arena: Allocator, id: u32, extended: bool, text: Bytes) !?Collision {
    var fields: Fields = .{ .rest = text };
    const label = if (extended) fields.next() else "";
    const kind = if (extended) fields.next() else "rect";
    const shape: Collision.Shape = if (is(kind, "rect") or is(kind, "ellipse")) blk: {
        const a = fields.point() orelse return null;
        const b = fields.point() orelse return null;
        const box: model.Clip = .{
            .left = @min(a.x, b.x),
            .top = @min(a.y, b.y),
            .right = @max(a.x, b.x),
            .bottom = @max(a.y, b.y),
        };
        break :blk if (is(kind, "rect")) .{ .rect = box } else .{ .ellipse = box };
    } else if (is(kind, "circle")) blk: {
        const center = fields.point() orelse return null;
        const radius = number(i32, fields.next()) orelse return null;
        if (radius <= 0) return null;
        break :blk .{ .circle = .{ .center = center, .radius = radius } };
    } else if (is(kind, "polygon")) blk: {
        const count = std.mem.countScalar(u8, fields.rest, ',') + 1;
        if (count < 6 or count % 2 != 0) return null;
        const vertices = try arena.alloc(Collision.Point, count / 2);
        for (vertices) |*v| v.* = fields.point() orelse return null;
        break :blk .{ .polygon = vertices };
    } else if (is(kind, "region")) blk: {
        const file = fields.next();
        if (file.len == 0) return null;
        var rgb: [3]u8 = undefined;
        for (&rgb) |*component| component.* = number(u8, fields.next()) orelse return null;
        const invert = fields.next();
        if (invert.len != 0 and !is(invert, "true") and !is(invert, "false")) return null;
        const mask = try arena.create(Collision.Mask);
        mask.* = .{ .file = file, .rgb = rgb, .inverted = is(invert, "true") };
        break :blk .{ .region = mask };
    } else return null;
    const name = if (extended) label else fields.next();
    if (name.len == 0) return null;
    return .{ .id = id, .name = name, .shape = shape };
}

fn inside(box: model.Clip, x: i32, y: i32) bool {
    return x >= box.left and x < box.right and y >= box.top and y < box.bottom;
}

fn contains(shape: Collision.Shape, x: i32, y: i32) bool {
    switch (shape) {
        .rect => |box| return inside(box, x, y),
        .ellipse => |box| {
            if (!inside(box, x, y)) return false;
            const dx: f64 = @floatFromInt(2 * @as(i64, x) - box.left - box.right);
            const dy: f64 = @floatFromInt(2 * @as(i64, y) - box.top - box.bottom);
            const nx = dx / @as(f64, @floatFromInt(@as(i64, box.right) - box.left));
            const ny = dy / @as(f64, @floatFromInt(@as(i64, box.bottom) - box.top));
            return nx * nx + ny * ny <= 1;
        },
        .circle => |circle| {
            const dx = @as(i64, x) - circle.center.x;
            const dy = @as(i64, y) - circle.center.y;
            const r: i64 = circle.radius;
            if (@abs(dx) > r or @abs(dy) > r) return false;
            return dx * dx + dy * dy <= r * r;
        },
        .polygon => |points| {
            // Even-odd fill also handles crossing edges. Widen before
            // subtraction and multiplication for signed shell coordinates.
            var odd = false;
            var prev = points[points.len - 1];
            for (points) |v| {
                defer prev = v;
                if ((v.y > y) == (prev.y > y)) continue;
                const left = (@as(i128, x) - v.x) * (@as(i128, prev.y) - v.y);
                const right = (@as(i128, y) - v.y) * (@as(i128, prev.x) - v.x);
                if (if (prev.y > v.y) left < right else left > right) odd = !odd;
            }
            return odd;
        },
        .region => |mask| {
            const bitmap = mask.bitmap orelse return false;
            if (x < 0 or y < 0 or x >= bitmap.width or y >= bitmap.height) return false;
            const p = bitmap.at(@intCast(x), @intCast(y));
            const matches = p.r == mask.rgb[0] and p.g == mask.rgb[1] and p.b == mask.rgb[2];
            return matches != mask.inverted;
        },
    }
}

/// Groups are collected in actual paint order, with the first record
/// within a group nearest the viewer. Coordinates are relative to the
/// owning Surface, not the PNG of an individual animation pattern.
pub const Layout = struct {
    const Group = struct { regions: []const Collision, offset: model.Offset };

    foreground: std.ArrayList(Group) = .empty,
    background: std.ArrayList(Group) = .empty,
    base: []const Collision = &.{},
    base_offset: model.Offset = .{},
    base_clip: ?model.Clip = null,
    // Logical far edges before animation layers enlarge or move the canvas.
    base_width: u32 = 0,
    base_height: u32 = 0,
    x: i32 = 0,
    y: i32 = 0,

    pub fn add(self: *Layout, arena: Allocator, regions: []const Collision, background: bool, offset: model.Offset) !void {
        if (regions.len == 0) return;
        const groups = if (background) &self.background else &self.foreground;
        try groups.append(arena, .{ .regions = regions, .offset = offset });
    }

    pub fn hit(self: *const Layout, x: i32, y: i32) Bytes {
        const local_x = std.math.cast(i32, @as(i64, x) - self.x) orelse return "";
        const local_y = std.math.cast(i32, @as(i64, y) - self.y) orelse return "";
        if (groupHit(self.foreground.items, local_x, local_y)) |name| return name;
        if (self.base_clip == null or inside(self.base_clip.?, local_x, local_y)) {
            if (first(.{ .regions = self.base, .offset = self.base_offset }, local_x, local_y)) |name| return name;
        }
        return groupHit(self.background.items, local_x, local_y) orelse "";
    }

    fn groupHit(groups: []const Group, x: i32, y: i32) ?Bytes {
        var it = std.mem.reverseIterator(groups);
        while (it.next()) |group| if (first(group, x, y)) |name| return name;
        return null;
    }

    fn first(group: Group, x: i32, y: i32) ?Bytes {
        const local_x = std.math.sub(i32, x, group.offset.x) catch return null;
        const local_y = std.math.sub(i32, y, group.offset.y) catch return null;
        for (group.regions) |c| if (contains(c.shape, local_x, local_y)) return c.name;
        return null;
    }
};

test "collision geometry rejects bounding box corners and handles crossing polygons" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { spec: []const u8, x: i32, y: i32, yes: bool }{
        .{ .spec = "Ear,ellipse,-4,-3,4,3", .x = -3, .y = -2, .yes = false },
        .{ .spec = "Ear,ellipse,4,3,-4,-3", .x = 0, .y = -2, .yes = true },
        .{ .spec = "Eye,circle,10,-12,5", .x = 13, .y = -9, .yes = true },
        .{ .spec = "Eye,circle,10,-12,5", .x = 14, .y = -8, .yes = false },
        .{ .spec = "Bow,polygon,-5,-5,5,5,-5,5,5,-5", .x = 0, .y = -4, .yes = true },
        .{ .spec = "Bow,polygon,-5,-5,5,5,-5,5,5,-5", .x = 4, .y = 0, .yes = false },
        .{ .spec = "Huge,polygon,-2147483648,-2147483648,2147483647,-2147483648,2147483647,2147483647", .x = 10, .y = 0, .yes = true },
    };
    for (cases) |case| {
        const region = try parse(a, 0, true, case.spec) orelse return error.InvalidCollision;
        try testing.expectEqual(case.yes, contains(region.shape, case.x, case.y));
    }
    try testing.expect(try parse(a, 0, true, "Bad,polygon,1,1,1,3,4") == null);
    try testing.expect(try parse(a, 0, true, "Bad,circle,0,0,-5") == null);
}
