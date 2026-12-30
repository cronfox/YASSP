const std = @import("std");
const m = @import("model.zig");
const testing = std.testing;

fn integer(raw: m.Bytes) !i32 {
    if (std.mem.findScalar(u8, raw, '_') != null) return error.InvalidBalloonCoordinate;
    const value = std.fmt.parseInt(i32, raw, 10) catch return error.InvalidBalloonCoordinate;
    if (@abs(value) > 1 << 20) return error.InvalidBalloonCoordinate;
    return value;
}

fn absolute(raw: ?m.Bytes, fallback: i32) !i32 {
    return integer(raw orelse return fallback);
}

// Only UKADOC's *1 fields use far-edge coordinates. A second minus escapes
// that interpretation; inherited defaults are already in bitmap coordinates.
fn coordinate(raw: ?m.Bytes, extent: i32, fallback: i32) !i32 {
    const text = raw orelse return fallback;
    if (std.mem.startsWith(u8, text, "--")) return integer(text[1..]);
    const value = try integer(text);
    return if (value < 0) extent + value else value;
}

// SSP 2.9.53f applies a second far-edge interpretation only to validrect's
// right and bottom. For a 65px image, -80 resolves to -15, then to 50.
// A span shorter than 16px is interpreted as an inset before clipping.
fn farEdge(raw: ?m.Bytes, extent: i32, start: i32, fallback: i32) !i32 {
    const value = try coordinate(raw, extent, fallback);
    const edge = if (value <= 0) extent + value else value;
    return if (edge - start < 16) extent - edge else edge;
}

fn point(fields: *const m.Fields, comptime key: m.Bytes, size: m.Point, default: m.Point) !m.Point {
    return .{
        .x = try coordinate(fields.get(key ++ ".x"), size.x, default.x),
        .y = try coordinate(fields.get(key ++ ".y"), size.y, default.y),
    };
}

fn clipped(rect: m.Rect, size: m.Point) m.Rect {
    const left = std.math.clamp(rect.left, 0, size.x);
    const top = std.math.clamp(rect.top, 0, size.y);
    return .{
        .left = left,
        .top = top,
        .right = std.math.clamp(rect.right, left, size.x),
        .bottom = std.math.clamp(rect.bottom, top, size.y),
    };
}

fn boxValue(fields: *const m.Fields, multiline: bool, comptime name: m.Bytes, single: i32, multi: i32) !i32 {
    const key = "communicatebox." ++ name;
    return if (multiline) absolute(fields.local.get(key), multi) else absolute(fields.get(key), single);
}

fn inputBox(fields: *const m.Fields, size: m.Point, multiline: bool) !m.Rect {
    // balloonc5s.txt describes the textarea and its button row together.
    const x = try boxValue(fields, multiline, "x", 20, 8);
    const y = try boxValue(fields, multiline, "y", 21, 8);
    const width = try boxValue(fields, multiline, "width", 360, size.x - 16);
    const height = try boxValue(fields, multiline, "height", 20, size.y - 16);
    return clipped(.{ .left = x, .top = y, .right = x + width, .bottom = y + height }, size);
}

fn alignment(raw: ?m.Bytes) ?m.Position {
    const text = raw orelse return null;
    if (std.ascii.eqlIgnoreCase(text, "center") or std.ascii.eqlIgnoreCase(text, "top")) return .top;
    if (std.ascii.eqlIgnoreCase(text, "bottom")) return .bottom;
    return null;
}

pub fn position(fields: *const m.Fields) m.Position {
    return alignment(fields.get("windowposition.x")) orelse alignment(fields.base.get("windowposition.x")) orelse .side;
}

// Layout and metrics can read the same descriptor on every animation tick.
var warned_window_x: std.atomic.Value(bool) = .init(false);

fn windowX(raw: ?m.Bytes) !i32 {
    const text = raw orelse return 0;
    if (alignment(text) != null) return 0;
    const digits = std.mem.trimStart(u8, text, "+-");
    if (digits.len == 0 or text.len - digits.len > 1 or std.mem.findNone(u8, digits, "0123456789") != null) {
        if (!warned_window_x.swap(true, .monotonic))
            std.log.warn("Balloon: unsupported windowposition.x; expected an offset, center, top or bottom. Using 0.", .{});
        return 0;
    }
    return integer(text);
}

pub fn windowOffset(fields: *const m.Fields) !m.Point {
    return .{
        .x = try windowX(fields.get("windowposition.x")),
        .y = try absolute(fields.get("windowposition.y"), 0),
    };
}

fn numberAxis(fields: *const m.Fields, comptime key: m.Bytes, comptime alias: m.Bytes) ?m.Bytes {
    return fields.local.get(key) orelse fields.local.get(alias) orelse fields.base.get(key) orelse fields.base.get(alias);
}

test "Balloon DPI is global while screen containment follows the selected image" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const fields = try @import("descriptor.zig").parse(arena.allocator(), "dpi,144\nwindowposition.limit,0", "dpi,192\nwindowposition.limit,1");
    const side = try resolve(&fields, 360, 160, null);
    try testing.expect(side.limit);
    try testing.expectEqual(144, side.dpi);
    try testing.expectEqual(100, displayPercent(150, 96, side.dpi));
    try testing.expectEqual(125, displayPercent(125, 144, side.dpi));
    const global = try resolve(&.{ .base = fields.base }, 360, 160, null);
    try testing.expect(!global.limit);
    try testing.expectEqual(150, displayPercent(100, 144, (try resolve(&.{}, 300, 160, null)).dpi));
}

pub fn displayPercent(user_zoom: u32, display_dpi: u32, recommended: u32) u32 {
    const physical = if (display_dpi == 0) 96 else display_dpi;
    const percent = (@as(u64, user_zoom) * physical + recommended / 2) / recommended;
    return @intCast(std.math.clamp(percent, 1, 400));
}

fn preferredDpi(fields: *const m.Fields) u32 {
    const dpi = std.fmt.parseUnsigned(u32, fields.base.get("dpi") orelse return 96, 10) catch return 96;
    return if (dpi == 0) 96 else dpi;
}

pub fn windowLimit(fields: *const m.Fields) bool {
    return @import("descriptor.zig").boolean(fields.get("windowposition.limit"), true);
}

/// Resolve relative coordinates for this bitmap, not for the whole resource.
/// Clip text areas here, but leave optional points signed so the painter can
/// clip the original artwork without moving it to the edge.
pub fn resolve(fields: *const m.Fields, width: u32, height: u32, input: ?u32) !m.Geometry {
    const w: i32 = @intCast(width);
    const h: i32 = @intCast(height);
    const size: m.Point = .{ .x = w, .y = h };
    // Only descript.txt chooses the default positions. An individual image
    // may still override the writing direction and hence the active axes.
    const rotated = std.mem.eql(u8, fields.base.get("vertical") orelse "0", "1");
    const vertical = std.mem.eql(u8, fields.get("vertical") orelse "0", "1");
    const vertical_rect = rotated and !fields.base.contains("validrect.left") and !fields.base.contains("validrect.right") and
        !fields.base.contains("validrect.top") and !fields.base.contains("validrect.bottom");
    const left = try coordinate(fields.get("validrect.left"), w, if (vertical_rect) 15 else 0);
    const top = try coordinate(fields.get("validrect.top"), h, 0);
    const valid = clipped(.{
        .left = left,
        .top = top,
        .right = try farEdge(fields.get("validrect.right"), w, left, w),
        .bottom = try farEdge(fields.get("validrect.bottom"), h, top, if (vertical_rect) h else h - 15),
    }, size);

    const ox = fields.get("origin.x");
    const oy = fields.get("origin.y");
    const x = try coordinate(ox, w, if (rotated) w - 14 else if (oy != null) valid.left else 14);
    const y = try coordinate(oy, h, if (!rotated and ox != null) valid.top else 14);
    const arrows = [2]m.Point{
        try point(fields, "arrow0", size, if (rotated) .{ .x = w - 15, .y = h - 20 } else .{ .x = w - 20, .y = 15 }),
        try point(fields, "arrow1", size, if (rotated) .{ .x = 15, .y = h - 20 } else .{ .x = w - 20, .y = h - 15 }),
    };
    const marker: m.Point = if (rotated) .{ .x = 15, .y = 20 } else .{ .x = 20, .y = h - 15 };
    return .{
        .valid = valid,
        .origin = .{
            .x = std.math.clamp(x, valid.left, valid.right),
            .y = std.math.clamp(y, valid.top, valid.bottom),
        },
        .wrap = if (vertical)
            std.math.clamp(try coordinate(fields.get("wordwrappoint.y"), h, valid.bottom), valid.top, valid.bottom)
        else
            std.math.clamp(try coordinate(fields.get("wordwrappoint.x"), w, valid.right), valid.left, valid.right),
        .vertical = vertical,
        .arrow = arrows,
        .wait = try point(fields, "clickwaitmarker", size, arrows[1]),
        .online = try point(fields, "onlinemarker", size, marker),
        .sstp = try point(fields, "sstpmarker", size, marker),
        .sender = try point(fields, "sstpmessage", size, if (rotated) .{ .x = 15, .y = 40 } else .{ .x = 40, .y = h - 15 }),
        .sender_end = if (vertical)
            try coordinate(fields.get("sstpmessage.yb"), h, h - 1)
        else
            try coordinate(fields.get("sstpmessage.xr"), w, w - 1),
        .number = .{
            .x = try coordinate(numberAxis(fields, "number.x", "number.xr"), w, if (rotated) 30 else w - 30),
            .y = try coordinate(numberAxis(fields, "number.y", "number.yb"), h, h - 30),
        },
        .box = try inputBox(fields, size, input == 5),
        .offset = try windowOffset(fields),
        .position = position(fields),
        .limit = windowLimit(fields),
        .dpi = preferredDpi(fields),
    };
}

test "horizontal geometry resolves inherited positions against each bitmap" {
    var fields: m.Fields = .{};
    defer fields.base.deinit(testing.allocator);
    defer fields.local.deinit(testing.allocator);
    try fields.base.put(testing.allocator, "origin.x", "20");
    try fields.base.put(testing.allocator, "origin.y", "20");
    try fields.base.put(testing.allocator, "validrect.right", "0");
    try fields.base.put(testing.allocator, "arrow1.x", "-17");
    try fields.local.put(testing.allocator, "origin.y", "40");
    try fields.local.put(testing.allocator, "arrow1.y", "--4");
    try fields.local.put(testing.allocator, "clickwaitmarker.x", "--7");
    const geo = try resolve(&fields, 200, 120, null);
    try testing.expectEqual(m.Rect{ .left = 0, .top = 0, .right = 200, .bottom = 105 }, geo.valid);
    try testing.expectEqual(m.Point{ .x = 20, .y = 40 }, geo.origin);
    try testing.expectEqual(200, geo.wrap);
    try testing.expectEqual(m.Point{ .x = 183, .y = -4 }, geo.arrow[1]);
    try testing.expectEqual(m.Point{ .x = -7, .y = -4 }, geo.wait);
    try testing.expectEqual(m.Point{ .x = 20, .y = 105 }, geo.online);
    try testing.expectEqual(199, geo.sender_end);
    try testing.expectEqual(83, (try resolve(&fields, 100, 80, null)).arrow[1].x);
}

test "origin respects valid bounds and one-axis horizontal overrides" {
    var fields: m.Fields = .{};
    defer fields.base.deinit(testing.allocator);
    try fields.base.put(testing.allocator, "validrect.left", "6");
    try fields.base.put(testing.allocator, "validrect.top", "25");
    try fields.base.put(testing.allocator, "validrect.right", "-10");
    try fields.base.put(testing.allocator, "validrect.bottom", "0");
    const geo = try resolve(&fields, 100, 75, null);
    try testing.expectEqual(m.Point{ .x = 14, .y = 25 }, geo.origin);
    try testing.expectEqual(90, geo.wrap);
    try testing.expectEqual(75, geo.valid.bottom);
    try fields.base.put(testing.allocator, "origin.y", "-35");
    try testing.expectEqual(m.Point{ .x = 6, .y = 40 }, (try resolve(&fields, 100, 75, null)).origin);
}

test "vertical defaults and direction-specific sender and wrap axes" {
    var fields: m.Fields = .{};
    defer fields.base.deinit(testing.allocator);
    try fields.base.put(testing.allocator, "vertical", "1");
    try fields.base.put(testing.allocator, "wordwrappoint.x", "32");
    try fields.base.put(testing.allocator, "wordwrappoint.y", "-12");
    try fields.base.put(testing.allocator, "sstpmessage.xr", "90");
    try fields.base.put(testing.allocator, "sstpmessage.yb", "-7");
    const geo = try resolve(&fields, 150, 110, null);
    try testing.expect(geo.vertical);
    try testing.expectEqual(m.Rect{ .left = 15, .top = 0, .right = 150, .bottom = 110 }, geo.valid);
    try testing.expectEqual(m.Point{ .x = 136, .y = 14 }, geo.origin);
    try testing.expectEqual(98, geo.wrap);
    try testing.expectEqual(m.Point{ .x = 135, .y = 90 }, geo.arrow[0]);
    try testing.expectEqual(m.Point{ .x = 15, .y = 90 }, geo.wait);
    try testing.expectEqual(m.Point{ .x = 15, .y = 20 }, geo.sstp);
    try testing.expectEqual(m.Point{ .x = 15, .y = 40 }, geo.sender);
    try testing.expectEqual(103, geo.sender_end);
    try testing.expectEqual(m.Point{ .x = 30, .y = 80 }, geo.number);

    try fields.base.put(testing.allocator, "validrect.right", "-26");
    const partial = try resolve(&fields, 150, 110, null);
    try testing.expectEqual(m.Rect{ .left = 0, .top = 0, .right = 124, .bottom = 95 }, partial.valid);
    try testing.expectEqual(124, partial.origin.x);
}

test "per-image direction changes the flow but does not rotate inherited positions" {
    var fields: m.Fields = .{};
    defer fields.base.deinit(testing.allocator);
    defer fields.local.deinit(testing.allocator);
    try fields.base.put(testing.allocator, "number.xr", "-12");
    try fields.base.put(testing.allocator, "number.y", "36");
    try fields.local.put(testing.allocator, "number.x", "11");
    try fields.local.put(testing.allocator, "number.yb", "-13");
    try fields.local.put(testing.allocator, "vertical", "1");
    const geo = try resolve(&fields, 220, 170, null);
    try testing.expect(geo.vertical);
    try testing.expectEqual(m.Point{ .x = 14, .y = 14 }, geo.origin);
    try testing.expectEqual(155, geo.wrap);
    try testing.expectEqual(m.Point{ .x = 200, .y = 15 }, geo.arrow[0]);
    try testing.expectEqual(m.Point{ .x = 11, .y = 157 }, geo.number);
    try testing.expectEqual(169, geo.sender_end);
}

test "window offsets are signed, and numeric overrides keep global centering" {
    var fields: m.Fields = .{};
    defer fields.base.deinit(testing.allocator);
    defer fields.local.deinit(testing.allocator);
    try fields.base.put(testing.allocator, "windowposition.y", "-8");
    try fields.local.put(testing.allocator, "windowposition.x", "-12");
    const side = try resolve(&fields, 100, 50, null);
    try testing.expectEqual(m.Position.side, side.position);
    try testing.expectEqual(m.Point{ .x = -12, .y = -8 }, side.offset);
    for ([_]m.Bytes{ "left", "right", "free" }) |invalid| {
        try fields.local.put(testing.allocator, "windowposition.x", invalid);
        const fallback = try resolve(&fields, 100, 50, null);
        try testing.expectEqual(m.Position.side, fallback.position);
        try testing.expectEqual(m.Point{ .x = 0, .y = -8 }, fallback.offset);
    }
    try fields.local.put(testing.allocator, "windowposition.x", "-12");
    try fields.base.put(testing.allocator, "windowposition.x", "center");
    try testing.expectEqual(m.Position.top, (try resolve(&fields, 100, 50, null)).position);
    try fields.local.put(testing.allocator, "windowposition.x", "bottom");
    const bottom = try resolve(&fields, 100, 50, null);
    try testing.expectEqual(m.Position.bottom, bottom.position);
    try testing.expectEqual(0, bottom.offset.x);
}

test "c5 input area does not inherit single-line coordinates and clips at image edges" {
    var fields: m.Fields = .{};
    defer fields.base.deinit(testing.allocator);
    defer fields.local.deinit(testing.allocator);
    try fields.base.put(testing.allocator, "communicatebox.x", "-4");
    try fields.base.put(testing.allocator, "communicatebox.width", "56");
    try fields.base.put(testing.allocator, "communicatebox.height", "12");
    const single = try resolve(&fields, 150, 100, 1);
    try testing.expectEqual(m.Rect{ .left = 0, .top = 21, .right = 52, .bottom = 33 }, single.box);
    const multi = try resolve(&fields, 150, 100, 5);
    try testing.expectEqual(m.Rect{ .left = 8, .top = 8, .right = 142, .bottom = 92 }, multi.box);
    try fields.local.put(testing.allocator, "communicatebox.width", "70");
    try fields.local.put(testing.allocator, "communicatebox.height", "150");
    try testing.expectEqual(m.Rect{ .left = 8, .top = 8, .right = 78, .bottom = 100 }, (try resolve(&fields, 150, 100, 5)).box);
}

test "SSP resolves oversized far margins against the selected image before clipping" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const fields = try @import("descriptor.zig").parse(arena.allocator(), "validrect.bottom,80",
        \\origin.x,7
        \\origin.y,7
        \\validrect.left,7
        \\validrect.top,7
        \\validrect.right,-10
        \\validrect.bottom,-80
        \\wordwrappoint.x,-20
    );
    const small = try resolve(&fields, 140, 65, null);
    try testing.expectEqual(m.Rect{ .left = 7, .top = 7, .right = 130, .bottom = 50 }, small.valid);
    try testing.expectEqual(120, small.wrap);
    try testing.expectEqual(80, (try resolve(&fields, 140, 160, null)).valid.bottom);
}

test "SSP treats a far edge leaving less than 16 pixels as a margin on that axis only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const base = "validrect.left,7\nvalidrect.top,7\nvertical,1";
    const narrow = try @import("descriptor.zig").parse(arena.allocator(), base, "validrect.right,22\nvalidrect.bottom,23");
    try testing.expectEqual(m.Rect{ .left = 7, .top = 7, .right = 118, .bottom = 23 }, (try resolve(&narrow, 140, 65, null)).valid);
    const short = try @import("descriptor.zig").parse(arena.allocator(), base, "validrect.right,-160\nvalidrect.bottom,-43");
    try testing.expectEqual(m.Rect{ .left = 7, .top = 7, .right = 120, .bottom = 43 }, (try resolve(&short, 140, 65, null)).valid);
}

test "tiny backgrounds keep empty text regions and signed optional positions" {
    const tiny = try resolve(&.{}, 4, 3, 5);
    try testing.expectEqual(0, tiny.valid.width());
    try testing.expectEqual(0, tiny.box.width());
    try testing.expectEqual(0, tiny.box.height());
    try testing.expectEqual(m.Point{ .x = -16, .y = -12 }, tiny.arrow[1]);
}

test "an exact-size margin selects the far edge before the short-span adjustment" {
    var fields: m.Fields = .{};
    defer fields.base.deinit(testing.allocator);
    try fields.base.put(testing.allocator, "validrect.bottom", "-15");
    try testing.expectEqual(0, (try resolve(&fields, 100, 15, null)).valid.height());
    try fields.base.put(testing.allocator, "validrect.bottom", "-65");
    try testing.expectEqual(65, (try resolve(&fields, 100, 65, null)).valid.height());
}

test "untrusted descriptor coordinates are bounded before arithmetic" {
    var fields: m.Fields = .{};
    defer fields.local.deinit(testing.allocator);
    try fields.local.put(testing.allocator, "arrow0.y", "--1048577");
    try testing.expectError(error.InvalidBalloonCoordinate, resolve(&fields, 300, 200, null));
}
