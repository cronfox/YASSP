const std = @import("std");
const m = @import("model.zig");
const t = @import("../live_types.zig");
const sm = @import("../surface/model.zig");
const shell = @import("../surface/shell.zig");
const Bytes = m.Bytes;
const Offset = sm.BalloonOffset;
const Direction = Offset.Direction;

pub const coordinate_limit = 1 << 20;

const Source = enum { partner, descriptor, surface, scoped_surface };
const Axis = struct {
    const Entry = struct { value: ?Offset.Value = null, source: Source = .partner };
    entries: std.enums.EnumArray(Direction, Entry) = .initFill(.{}),

    // Keep each directional key independent. Within one priority the
    // later entry wins, including Shell overrides of Ghost fields.
    fn put(self: *Axis, offset: Offset, source: Source) void {
        const entry = self.entries.getPtr(offset.direction);
        if (@backingInt(source) >= @backingInt(entry.source))
            entry.* = .{ .value = offset.value, .source = source };
    }

    fn get(self: *const Axis, direction: Direction) Offset.Value {
        if (self.entries.get(direction).value) |v| return v;
        if (direction == .bottom) {
            if (self.entries.get(.center).value) |v| return v;
        }
        return self.entries.get(.any).value orelse 0;
    }

    fn coordinate(self: *const Axis, direction: Direction, override: ?t.BalloonPosition.Axis, origin: i64, mirror: bool) !i32 {
        const sign: i64 = if (mirror) -1 else 1;
        if (override) |adjustment| {
            const offset: i64 = if (adjustment.relative) @as(i64, try self.get(direction)) + adjustment.value else adjustment.value;
            const scripted = origin + sign * offset;
            // A valid script number may still overflow the placement bounds
            // after adding the image origin. Restore just this axis.
            if (@abs(scripted) <= coordinate_limit) return @intCast(scripted);
        }
        const described = origin + sign * (try self.get(direction));
        if (@abs(described) > coordinate_limit) return error.InvalidBalloonOffset;
        return @intCast(described);
    }
};

const Alignment = @typeInfo(@FieldType(t.BalloonPosition, "alignment")).optional.child;

pub fn parseAlignment(value: Bytes) Alignment {
    const is = std.ascii.eqlIgnoreCase;
    if (is(value, "left")) return .left;
    if (is(value, "right")) return .right;
    if (is(value, "top") or is(value, "center")) return .center;
    if (is(value, "bottom")) return .bottom;
    return .none;
}

const Layout = struct {
    x: Axis = .{},
    y: Axis = .{},
    alignment: ?Alignment = null,
    global_lock: bool = false,
    scope_lock: bool = false,

    fn put(self: *Layout, offset: Offset, source: Source) void {
        const axis = if (offset.axis == .x) &self.x else &self.y;
        axis.put(offset, source);
    }

    fn read(self: *Layout, descriptor: Bytes, scope: u32, comptime alignment_only: bool) void {
        const text = std.mem.cutPrefix(u8, descriptor, "\xef\xbb\xbf") orelse descriptor;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            const key, const raw = std.mem.cutScalar(u8, line, ',') orelse continue;
            const field = shell.BalloonField.parse(std.mem.trim(u8, key, " \t")) orelse continue;
            const value = std.mem.trim(u8, raw, " \t");
            const is = std.ascii.eqlIgnoreCase;
            if (field.scope == scope and is(field.name, "alignment")) {
                self.alignment = parseAlignment(value);
            } else if (alignment_only) {
                continue;
            } else if (is(field.name, "dontmove")) {
                if (field.scope != null and field.scope != scope) continue;
                const lock = if (field.scope == null) &self.global_lock else &self.scope_lock;
                if (is(value, "true") or is(value, "1")) lock.* = true;
                if (is(value, "false") or is(value, "0")) lock.* = false;
            } else if (field.scope == scope) {
                if (field.offset(value)) |offset| self.put(offset, .descriptor);
            } else if (scope > 1 and field.scope == 1) {
                if (field.offset(value)) |offset| self.put(offset, .partner);
            }
        }
    }
};

/// Resolve policy before selecting directional artwork and its geometry.
pub fn alignment(shell_text: Bytes, ghost_text: Bytes, scope: u32, policy: t.BalloonPosition) Alignment {
    if (policy.alignment) |forced| return forced;
    var layout: Layout = .{};
    layout.read(shell_text, scope, true);
    if (layout.alignment == null) layout.read(ghost_text, scope, true);
    return layout.alignment orelse .none;
}

pub fn side(shell_text: Bytes, ghost_text: Bytes, scope: u32, policy: t.BalloonPosition) ?bool {
    return switch (alignment(shell_text, ghost_text, scope, policy)) {
        .left => false,
        .right => true,
        .center, .bottom, .none => null,
    };
}

pub const Placement = struct {
    point: m.Point,
    alternate: ?m.Point = null,
    locked: bool = false,
    right: bool = false,
};

pub const LiveOptions = struct {
    const Base = struct { width: u32, height: u32, scale: @import("../desktop/scaling.zig").Axes };
    const Artwork = struct { bitmap: sm.Bitmap, geometry: m.Geometry };
    base: ?Base = null,
    alternate: ?Artwork = null,
};

/// Return the balloon's top left in character bitmap coordinates. The bitmap
/// may extend left/up of the shell's logical origin to fit negative layers.
pub fn place(shell_text: Bytes, surface: ?sm.Surface, scope: u32, id: u32, character: sm.Canvas, balloon: sm.Bitmap, geo: m.Geometry) !m.Point {
    return (try resolve(shell_text, "", surface, scope, null, id, character, balloon, geo, .{})).point;
}

pub fn live(shell_text: Bytes, ghost_text: Bytes, surface: ?sm.Surface, actor: *const t.Actor, id: u32, character: sm.Canvas, balloon: sm.Bitmap, geo: m.Geometry, options: LiveOptions) !Placement {
    return resolve(shell_text, ghost_text, surface, actor.scope, actor, id, character, balloon, geo, options);
}

fn resolve(shell_text: Bytes, ghost_text: Bytes, surface: ?sm.Surface, scope: u32, actor: ?*const t.Actor, id: u32, character: sm.Canvas, balloon: sm.Bitmap, geo: m.Geometry, options: LiveOptions) !Placement {
    var layout: Layout = .{};
    layout.read(ghost_text, scope, false);
    layout.read(shell_text, scope, false);
    if (surface) |s| {
        for (s.balloon_offsets) |offset| {
            if (offset.scope != null and offset.scope != scope) continue;
            layout.put(offset, if (offset.scope != null) .scoped_surface else .surface);
        }
    }
    const position = if (actor) |a| a.balloon_position else t.BalloonPosition{};
    const prefer_right = if (actor) |a| a.balloon_right else null;
    const selected = position.alignment orelse layout.alignment orelse .none;
    const direction: Direction = switch (selected) {
        .left => .left,
        .right => .right,
        .center => .center,
        .bottom => .bottom,
        .none => switch (geo.position) {
            .side => if (prefer_right orelse (id % 2 != 0)) .right else .left,
            .top => .center,
            .bottom => .bottom,
        },
    };
    var result: Placement = .{
        .point = try anchoredPoint(&layout, position, direction, character, options.base, balloon, geo),
        .locked = layout.global_lock or layout.scope_lock or position.locked,
        .right = direction == .right,
    };
    if (actor != null and selected == .none and geo.position == .side) {
        const other: Direction = if (direction == .left) .right else .left;
        // One-sided packs reuse the artwork, not the selected side's anchor.
        const art: LiveOptions.Artwork = options.alternate orelse .{ .bitmap = balloon, .geometry = geo };
        result.alternate = anchoredPoint(&layout, position, other, character, options.base, art.bitmap, art.geometry) catch |err| switch (err) {
            error.InvalidBalloonOffset => null,
        };
    }
    return result;
}

fn anchoredPoint(layout: *const Layout, position: t.BalloonPosition, direction: Direction, character: sm.Canvas, base: ?LiveOptions.Base, balloon: sm.Bitmap, geo: m.Geometry) !m.Point {
    return point(layout, position, direction, character, balloon, geo) catch |err| {
        const b = base orelse return err;
        const fallback: sm.Canvas = .{ .bitmap = .{
            .width = if (b.width == 0) 0 else @intCast(@max(1, @as(u64, b.width) * @abs(b.scale.x) / 10000)),
            .height = if (b.height == 0) 0 else @intCast(@max(1, @as(u64, b.height) * @abs(b.scale.y) / 10000)),
            .pixels = &.{},
        } };
        if (character.x == 0 and character.y == 0 and character.bitmap.width == fallback.bitmap.width and
            character.bitmap.height == fallback.bitmap.height) return err;
        // Expansion or movement can put just one side outside the coordinate
        // range. Keep the result in the displayed bitmap's coordinates.
        const p = try point(layout, position, direction, fallback, balloon, geo);
        return .{
            .x = std.math.sub(i32, p.x, character.x) catch return error.InvalidBalloonOffset,
            .y = std.math.sub(i32, p.y, character.y) catch return error.InvalidBalloonOffset,
        };
    };
}

fn point(layout: *const Layout, position: t.BalloonPosition, direction: Direction, character: sm.Canvas, balloon: sm.Bitmap, geo: m.Geometry) !m.Point {
    // The outer edges of the rendered image are already bitmap-relative.
    const left = -@as(i64, character.x);
    const top = -@as(i64, character.y);
    const right: i64 = character.bitmap.width;
    const bottom: i64 = character.bitmap.height;
    const bx = switch (direction) {
        .left => left - balloon.width,
        .right => right,
        .center, .bottom => left + @divTrunc(right - left - balloon.width, 2),
        .any => unreachable,
    } + geo.offset.x;
    const by = switch (direction) {
        // SSP aligns the bottom edge with the default image on this side
        // before applying windowposition.y and the shell or script offset.
        .left, .right => blk: {
            const index = @intFromBool(direction == .right);
            const height = geo.side_heights[index] orelse geo.side_heights[index ^ 1] orelse balloon.height;
            break :blk top + height - balloon.height;
        },
        .center => top - balloon.height,
        .bottom => bottom,
        .any => unreachable,
    } + geo.offset.y;
    return .{
        .x = try layout.x.coordinate(direction, position.x, bx, direction == .right),
        .y = try layout.y.coordinate(direction, position.y, by, false),
    };
}

const testing = std.testing;
const character_image: sm.Canvas = .{ .bitmap = .{ .width = 110, .height = 175, .pixels = &.{} }, .x = -10, .y = -15 };
const balloon_image: sm.Bitmap = .{ .width = 40, .height = 30, .pixels = &.{} };

test "balloon placement mirrors only the shell offset, using the selected character's alignment" {
    const text = "\xef\xbb\xbfchar0.balloon.offsetx,8\r\n" ++
        \\SAKURA.balloon.offsetxr,21
        \\sakura.balloon.offsetyl,-7
        \\kero.balloon.alignment,left
        \\char1.balloon.offsetx,-6
        \\char12.balloon.alignment, right
        \\char12.balloon.offsetx,6
    ;
    var geo = std.mem.zeroes(m.Geometry);
    geo.offset = .{ .x = 3, .y = -4 };
    try testing.expectEqual(m.Point{ .x = -19, .y = 4 }, try place(text, null, 0, 2, character_image, balloon_image, geo));
    try testing.expectEqual(m.Point{ .x = 92, .y = 11 }, try place(text, null, 0, 3, character_image, balloon_image, geo));
    try testing.expectEqual(m.Point{ .x = -33, .y = 11 }, try place(text, null, 1, 1, character_image, balloon_image, geo));
    try testing.expectEqual(m.Point{ .x = 107, .y = 11 }, try place(text, null, 12, 0, character_image, balloon_image, geo));
}

test "balloon placement uses per-axis surface overrides, including zero and appended aliases" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const parsed = try shell.parse(arena.allocator(), &.{.{ .name = "surfaces.txt", .text =
        \\surface1-2
        \\{
        \\offset.x,8
        \\balloon.offset.y,6
        \\sakura.balloon.offsetxr,25
        \\kero.balloon.offsetyr,-14
        \\}
        \\surface.append2
        \\{
        \\char0.balloon.offsetxr,0
        \\balloon.offsety,10
        \\}
    }}, &.{});
    const text =
        \\sakura.balloon.offsetxr,35
        \\sakura.balloon.offsety,20
        \\char12.balloon.offsetx,50
    ;
    const geo = std.mem.zeroes(m.Geometry);
    const first = parsed.surfaces.get(1);
    const second = parsed.surfaces.get(2);
    try testing.expectEqual(m.Point{ .x = 85, .y = 21 }, try place(text, first, 0, 1, character_image, balloon_image, geo));
    try testing.expectEqual(m.Point{ .x = 110, .y = 25 }, try place(text, second, 0, 1, character_image, balloon_image, geo));
    try testing.expectEqual(m.Point{ .x = 102, .y = 1 }, try place(text, second, 1, 1, character_image, balloon_image, geo));
    try testing.expectEqual(m.Point{ .x = -22, .y = 25 }, try place(text, second, 12, 0, character_image, balloon_image, geo));
}

test "balloon placement uses forced shell alignment for both axes and directional offsets" {
    const text =
        \\sakura.balloon.offsetxc,2
        \\sakura.balloon.offsetyc,4
        \\sakura.balloon.offsetyb,-3
        \\sakura.balloon.offsetxr,8
        \\sakura.balloon.offsetyl,10
        \\sakura.balloon.alignment,
    ;
    var geo = std.mem.zeroes(m.Geometry);
    try testing.expectEqual(m.Point{ .x = 42, .y = -11 }, try place(text ++ "top", null, 0, 1, character_image, balloon_image, geo));
    try testing.expectEqual(m.Point{ .x = 42, .y = 172 }, try place(text ++ "bottom", null, 0, 0, character_image, balloon_image, geo));
    geo.position = .bottom;
    try testing.expectEqual(m.Point{ .x = 42, .y = -11 }, try place(text ++ "center", null, 0, 1, character_image, balloon_image, geo));
    try testing.expectEqual(m.Point{ .x = -30, .y = 25 }, try place(text ++ "left", null, 0, 1, character_image, balloon_image, geo));
    geo.position = .top;
    try testing.expectEqual(m.Point{ .x = 102, .y = 15 }, try place(text ++ "right", null, 0, 0, character_image, balloon_image, geo));
}

test "side balloons use the requested side's default height even with opposite artwork and absolute offsets" {
    // One-sided artwork 4 has its own window offset. SSP still uses image
    // 1's baseline on the right, not the baseline for the even artwork ID.
    const skin = "sakura.balloon.offsetx,13\nsakura.balloon.offsety,17";
    const character: sm.Canvas = .{ .bitmap = .{ .width = 160, .height = 180, .pixels = &.{} } };
    const image: sm.Bitmap = .{ .width = 200, .height = 180, .pixels = &.{} };
    var geo = std.mem.zeroes(m.Geometry);
    geo.offset = .{ .x = 7, .y = 40 };
    geo.side_heights = .{ 110, 125 };
    var actor: t.Actor = .{ .balloon_position = .{
        .alignment = .right,
        .x = .{ .value = 0, .relative = false },
        .y = .{ .value = 0, .relative = false },
    } };
    const fixed = try live(skin, "", null, &actor, 4, character, image, geo, .{});
    try testing.expectEqual(m.Point{ .x = 167, .y = -15 }, fixed.point);

    actor.balloon_position.alignment = .none;
    actor.balloon_position.y = .{ .value = 6, .relative = true };
    const automatic = try live(skin, "", null, &actor, 4, character, image, geo, .{});
    try testing.expectEqual(m.Point{ .x = -193, .y = -7 }, automatic.point);
    try testing.expectEqual(m.Point{ .x = 167, .y = 8 }, automatic.alternate.?);
}

test "a single default balloon anchors shorter images on either side" {
    var geo = std.mem.zeroes(m.Geometry);
    geo.side_heights = .{ 50, null };
    try testing.expectEqual(m.Point{ .x = 110, .y = 35 }, try place("", null, 0, 3, character_image, balloon_image, geo));
    geo.side_heights = .{ null, 45 };
    try testing.expectEqual(m.Point{ .x = -30, .y = 30 }, try place("", null, 0, 2, character_image, balloon_image, geo));
}

test "balloon placement centers above and below the logical surface with independent bottom fallbacks" {
    const text =
        \\sakura.balloon.alignment,none
        \\sakura.balloon.offsetx,10
        \\sakura.balloon.offsetxc,4
        \\sakura.balloon.offsety,9
        \\sakura.balloon.offsetyb,-8
    ;
    var geo = std.mem.zeroes(m.Geometry);
    geo.side_heights = .{ 50, 60 };
    geo.position = .top;
    geo.offset.y = -5;
    try testing.expectEqual(m.Point{ .x = 44, .y = -11 }, try place(text, null, 0, 0, character_image, balloon_image, geo));
    geo.position = .bottom;
    try testing.expectEqual(m.Point{ .x = 44, .y = 162 }, try place(text, null, 0, 1, character_image, balloon_image, geo));
}

test "windowposition.limit leaves the script-relative top and bottom contact points in image coordinates" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const skin = "sakura.balloon.offsetxc,8\nsakura.balloon.offsetyc,-2\nsakura.balloon.offsetxb,-7";
    const actor = t.Actor{ .balloon_position = .{
        .x = .{ .value = -3, .relative = true },
        .y = .{ .value = 5, .relative = true },
    } };
    inline for ([_]struct { keyword: Bytes, sidecar: Bytes, expected: m.Point }{
        .{ .keyword = "center", .sidecar = "windowposition.limit,0", .expected = .{ .x = 54, .y = -18 } },
        .{ .keyword = "top", .sidecar = "windowposition.limit,1", .expected = .{ .x = 54, .y = -18 } },
        .{ .keyword = "bottom", .sidecar = "windowposition.limit,0", .expected = .{ .x = 39, .y = 172 } },
    }) |case| {
        const base = "windowposition.x," ++ case.keyword ++ "\nwindowposition.y,-6";
        const local = "windowposition.x,9\n" ++ case.sidecar;
        const fields = try @import("descriptor.zig").parse(arena.allocator(), base, local);
        const geo = try @import("geometry.zig").resolve(&fields, balloon_image.width, balloon_image.height, null);
        const placed = try live(skin, "", null, &actor, 1, character_image, balloon_image, geo, .{});
        try testing.expectEqual(case.expected, placed.point);
        try testing.expect(placed.alternate == null);
    }
}

test "live balloon automatic sides resolve distinct layered offsets before script and window adjustments" {
    const ghost =
        \\sakura.balloon.alignment,bottom
        \\sakura.balloon.offsetxl,16
        \\sakura.balloon.offsetxr,7
        \\sakura.balloon.offsety,9
    ;
    const skin =
        \\char0.balloon.alignment,none
        \\char0.balloon.offsetx,5
        \\char0.balloon.offsetyr,-4
    ;
    const surface: sm.Surface = .{ .id = 0, .balloon_offsets = &.{
        .{ .scope = 0, .axis = .x, .direction = .right, .value = 3 },
    } };
    var geo = std.mem.zeroes(m.Geometry);
    geo.offset = .{ .x = 3, .y = -2 };
    var actor: t.Actor = .{};
    const initial = try live(skin, ghost, surface, &actor, 1, character_image, balloon_image, geo, .{});
    try testing.expectEqual(m.Point{ .x = 110, .y = 9 }, initial.point);
    try testing.expectEqual(m.Point{ .x = -11, .y = 22 }, initial.alternate.?);

    actor.balloon_position = .{
        .x = .{ .value = -8, .relative = true },
        .y = .{ .value = -1, .relative = false },
    };
    const moved = try live(skin, ghost, surface, &actor, 0, character_image, balloon_image, geo, .{});
    try testing.expectEqual(m.Point{ .x = -19, .y = 12 }, moved.point);
    try testing.expectEqual(m.Point{ .x = 118, .y = 12 }, moved.alternate.?);
    actor.balloon_position.alignment = .right;
    const fixed = try live(skin, ghost, surface, &actor, 0, character_image, balloon_image, geo, .{});
    try testing.expectEqual(moved.alternate.?, fixed.point);
    try testing.expect(fixed.alternate == null);
}

test "live balloon side chooses explicit artwork before geometry and respects automatic display preference" {
    const ghost = "kero.balloon.alignment,right\n";
    const skin = "char1.balloon.alignment,left\n";
    var actor: t.Actor = .{ .scope = 1, .balloon_right = true };
    try testing.expectEqual(true, side("", ghost, 1, .{}));
    try testing.expectEqual(false, side(skin, ghost, 1, .{}));
    try testing.expectEqual(true, side(skin, ghost, 1, .{ .alignment = .right }));
    try testing.expect(side(skin, ghost, 1, .{ .alignment = .center }) == null);
    try testing.expect(side(skin, ghost, 1, .{ .alignment = .none }) == null);
    var geo = std.mem.zeroes(m.Geometry);
    const forced = try live(skin, ghost, null, &actor, 1, character_image, balloon_image, geo, .{});
    try testing.expect(!forced.right and forced.alternate == null);
    actor.balloon_position.alignment = .none;
    const preferred = try live(skin, ghost, null, &actor, 0, character_image, balloon_image, geo, .{});
    try testing.expect(preferred.right);
    try testing.expectEqual(m.Point{ .x = 110, .y = 15 }, preferred.point);
    try testing.expectEqual(forced.point, preferred.alternate.?);
    actor.balloon_right = false;
    const opposite = try live(skin, ghost, null, &actor, 1, character_image, balloon_image, geo, .{});
    try testing.expect(!opposite.right);
    try testing.expectEqual(preferred.point, opposite.alternate.?);
    geo.position = .top;
    actor.balloon_right = true;
    const above = try live(skin, ghost, null, &actor, 1, character_image, balloon_image, geo, .{});
    try testing.expect(!above.right and above.alternate == null);
    try testing.expectEqual(m.Point{ .x = 40, .y = -15 }, above.point);
}

test "live effective offset overflows restore only the affected descriptor axis" {
    const skin = "sakura.balloon.offsetx,8\nsakura.balloon.offsety,-6\n";
    const geo = std.mem.zeroes(m.Geometry);
    var actor: t.Actor = .{ .balloon_position = .{
        .x = .{ .value = -1048576, .relative = false },
        .y = .{ .value = 20, .relative = true },
    } };
    const moved = try live(skin, "", null, &actor, 0, character_image, balloon_image, geo, .{});
    try testing.expectEqual(m.Point{ .x = -22, .y = 29 }, moved.point);
    try testing.expectEqual(m.Point{ .x = 102, .y = 29 }, moved.alternate.?);
    actor.balloon_position.x = .{ .value = 0, .relative = false };
    actor.balloon_position.y = .{ .value = 1048576, .relative = true };
    const restored = try live(skin, "", null, &actor, 0, character_image, balloon_image, geo, .{});
    try testing.expectEqual(m.Point{ .x = -30, .y = 9 }, restored.point);
}

test "live extra scopes inherit partner offsets but not partner alignment or drag lock" {
    const ghost = "char42.balloon.offsetx,7\n";
    const skin = "kero.balloon.offsetx,12\nchar1.balloon.offsety,-3\nkero.balloon.dontmove,1\nkero.balloon.alignment,right";
    var geo = std.mem.zeroes(m.Geometry);
    geo.position = .bottom;
    const result = try live(skin, ghost, null, &.{ .scope = 42 }, 0, character_image, balloon_image, geo, .{});
    try testing.expectEqual(m.Point{ .x = 47, .y = 172 }, result.point);
    try testing.expect(result.alternate == null and !result.locked);
}

test "live balloon locks combine global and per-character keys after shell overrides" {
    const ghost = "balloon.dontmove,true\nchar42.balloon.dontmove,1\n";
    const skin = "char42.balloon.dontmove,0\n";
    const geo = std.mem.zeroes(m.Geometry);
    var actor: t.Actor = .{ .scope = 42 };
    try testing.expect((try live(skin, ghost, null, &actor, 0, character_image, balloon_image, geo, .{})).locked);
    const unlocked = skin ++ "balloon.dontmove,false\n";
    try testing.expect(!(try live(unlocked, ghost, null, &actor, 0, character_image, balloon_image, geo, .{})).locked);
    try testing.expect((try live("balloon.dontmove,0", ghost, null, &actor, 0, character_image, balloon_image, geo, .{})).locked);
    actor.balloon_position.locked = true;
    try testing.expect((try live(unlocked, ghost, null, &actor, 0, character_image, balloon_image, geo, .{})).locked);
}

test "live balloon absolute offsets ignore invalid metadata and auto placement tolerates an unusable opposite side" {
    const skin = "sakura.balloon.alignment,right\nsakura.balloon.offsetxr,bad";
    const geo = std.mem.zeroes(m.Geometry);
    var actor: t.Actor = .{ .balloon_position = .{ .alignment = .none } };
    const automatic = try live(skin, "", null, &actor, 0, character_image, balloon_image, geo, .{});
    try testing.expectEqual(m.Point{ .x = -30, .y = 15 }, automatic.point);
    try testing.expect(automatic.alternate == null);
    actor.balloon_position = .{
        .x = .{ .value = -10, .relative = false },
        .y = .{ .value = 6, .relative = true },
    };
    const fixed = try live(skin, "sakura.balloon.offsety,4", null, &actor, 0, character_image, balloon_image, geo, .{});
    try testing.expectEqual(m.Point{ .x = 120, .y = 25 }, fixed.point);
    try testing.expect(fixed.alternate == null);
    actor.balloon_position.x.?.relative = true;
    try testing.expectError(error.InvalidBalloonOffset, live(skin, "", null, &actor, 0, character_image, balloon_image, geo, .{}));
}

test "balloon placement rejects extreme selected coordinates without breaking standalone shell loading" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const parsed = try shell.parse(arena.allocator(), &.{.{ .name = "surfaces.txt", .text =
        \\surface0
        \\{
        \\balloon.offsetxr,-2147483648
        \\}
    }}, &.{});
    const geo = std.mem.zeroes(m.Geometry);
    const surface = parsed.surfaces.get(0);
    try testing.expectEqual(m.Point{ .x = -30, .y = 15 }, try place("", surface, 0, 0, character_image, balloon_image, geo));
    try testing.expectError(error.InvalidBalloonOffset, place("", surface, 0, 1, character_image, balloon_image, geo));
    try testing.expectError(error.InvalidBalloonOffset, place("sakura.balloon.offsety,1048577", null, 0, 0, character_image, balloon_image, geo));
    var moved = character_image;
    moved.x = std.math.minInt(i32);
    try testing.expectError(error.InvalidBalloonOffset, place("", null, 0, 0, moved, balloon_image, geo));
}
