const std = @import("std");
const m = @import("model.zig");
const sm = @import("../surface/model.zig");
const shell = @import("../surface/shell.zig");
const Bytes = m.Bytes;
const Offset = sm.BalloonOffset;
const Direction = Offset.Direction;

const Axis = struct {
    const Entry = struct { value: ?Offset.Value = null, scoped_surface: bool = false };
    entries: std.enums.EnumArray(Direction, Entry) = .initFill(.{}),

    // A scoped surface value wins over a common one even if written first.
    fn put(self: *Axis, offset: Offset, scoped_surface: bool) void {
        const entry = self.entries.getPtr(offset.direction);
        if (!entry.scoped_surface or scoped_surface)
            entry.* = .{ .value = offset.value, .scoped_surface = scoped_surface };
    }

    fn get(self: *const Axis, direction: Direction) Offset.Value {
        if (self.entries.get(direction).value) |v| return v;
        if (direction == .bottom) {
            if (self.entries.get(.center).value) |v| return v;
        }
        return self.entries.get(.any).value orelse 0;
    }
};

fn alignment(value: Bytes, automatic: Direction) Direction {
    const is = std.ascii.eqlIgnoreCase;
    if (is(value, "left")) return .left;
    if (is(value, "right")) return .right;
    if (is(value, "top") or is(value, "center")) return .center;
    if (is(value, "bottom")) return .bottom;
    return automatic;
}

/// Return the balloon's top left in character bitmap coordinates. The bitmap
/// may extend left/up of the shell's logical origin to fit negative layers.
pub fn place(shell_text: Bytes, surface: ?sm.Surface, scope: u32, id: u32, character: sm.Canvas, balloon: sm.Bitmap, geo: m.Geometry) !m.Point {
    const automatic: Direction = switch (geo.position) {
        .side => if (id % 2 == 0) .left else .right,
        .top => .center,
        .bottom => .bottom,
    };
    var direction = automatic;
    var x: Axis = .{};
    var y: Axis = .{};
    const text = std.mem.cutPrefix(u8, shell_text, "\xef\xbb\xbf") orelse shell_text;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const key, const raw = std.mem.cutScalar(u8, line, ',') orelse continue;
        const field = shell.BalloonField.parse(std.mem.trim(u8, key, " \t")) orelse continue;
        if (field.scope != scope) continue;
        const value = std.mem.trim(u8, raw, " \t");
        if (std.ascii.eqlIgnoreCase(field.name, "alignment")) {
            direction = alignment(value, automatic);
        } else if (field.offset(value)) |offset| {
            const axis = if (offset.axis == .x) &x else &y;
            axis.put(offset, false);
        }
    }
    if (surface) |s| {
        for (s.balloon_offsets) |offset| {
            if (offset.scope != null and offset.scope != scope) continue;
            const axis = if (offset.axis == .x) &x else &y;
            axis.put(offset, offset.scope != null);
        }
    }

    const dx = try x.get(direction);
    const dy = try y.get(direction);
    // The outer edges of the rendered image are already bitmap-relative.
    const left = -@as(i64, character.x);
    const top = -@as(i64, character.y);
    const right: i64 = character.bitmap.width;
    const bottom: i64 = character.bitmap.height;
    const bx = switch (direction) {
        .left => left - balloon.width + dx,
        .right => right - dx,
        .center, .bottom => left + @divTrunc(right - left - balloon.width, 2) + dx,
        .any => unreachable,
    } + geo.offset.x;
    const by = switch (direction) {
        .left, .right => top,
        .center => top - balloon.height,
        .bottom => bottom,
        .any => unreachable,
    } + dy + geo.offset.y;
    if (@abs(bx) > 1 << 20 or @abs(by) > 1 << 20) return error.InvalidBalloonOffset;
    return .{ .x = @intCast(bx), .y = @intCast(by) };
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

test "balloon placement centers above and below the logical surface with independent bottom fallbacks" {
    const text =
        \\sakura.balloon.alignment,none
        \\sakura.balloon.offsetx,10
        \\sakura.balloon.offsetxc,4
        \\sakura.balloon.offsety,9
        \\sakura.balloon.offsetyb,-8
    ;
    var geo = std.mem.zeroes(m.Geometry);
    geo.position = .top;
    geo.offset.y = -5;
    try testing.expectEqual(m.Point{ .x = 44, .y = -11 }, try place(text, null, 0, 0, character_image, balloon_image, geo));
    geo.position = .bottom;
    try testing.expectEqual(m.Point{ .x = 44, .y = 162 }, try place(text, null, 0, 1, character_image, balloon_image, geo));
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
