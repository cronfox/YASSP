const std = @import("std");
const m = @import("model.zig");
const Allocator = std.mem.Allocator;
const Bytes = m.Bytes;

// Longest prefix is "clickwait" followed by p<10 decimal digits>def.
fn actorStem(buf: *[32]u8, prefix: Bytes, scope: u32) Bytes {
    if (scope < 2) return std.fmt.bufPrint(buf, "{s}{c}", .{ prefix, "sk"[scope] }) catch unreachable;
    return std.fmt.bufPrint(buf, "{s}p{d}def", .{ prefix, scope }) catch unreachable;
}

/// backgrounds() emits canonical decimal scope and body IDs. Unlike Shell
/// assets, a zero-padded spelling is never tried as an alternative.
pub fn bodyNumber(digits: Bytes) ?u32 {
    if (digits.len == 0 or digits.len > 10 or (digits.len > 1 and digits[0] == '0')) return null;
    if (std.mem.findNone(u8, digits, "0123456789") != null) return null;
    return std.fmt.parseUnsigned(u32, digits, 10) catch null;
}

/// IDs are actual image numbers, including odd (right-facing) images.
pub fn backgrounds(arena: Allocator, scope: u32, id: u32, input: bool) ![]const Bytes {
    if (input) switch (id) {
        0 => return &.{"balloonc0.png"},
        1 => return &.{"balloonc1.png"},
        2 => return &.{"balloonc2.png"},
        3 => return &.{"balloonc3.png"},
        4 => return &.{"balloonc4.png"},
        5 => {},
        else => return error.InvalidBalloonInput,
    };

    // Only textarea falls back to the current speaker's body. In a static
    // scene there is no prior balloon selection, so the current ID is 0.
    const body_id = if (input) 0 else id;
    const first: usize = @intFromBool(input);
    const names = try arena.alloc(Bytes, first + 1 + @min(scope, 2));
    if (input) names[0] = "balloonc5.png";
    var actor = scope;
    var buf: [32]u8 = undefined;
    for (names[first..]) |*name| {
        name.* = try std.fmt.allocPrint(arena, "{s}{d}.png", .{ actorStem(&buf, "balloon", actor), body_id });
        actor = if (actor > 1) 1 else 0;
    }
    return names;
}

const Inventory = struct { count: u32, selected: ?u32 };

/// Count addressable IDs, not filenames: a kero or pNdef override shadows
/// the same ID from a fallback actor. Input boxes and sidecars never count.
pub fn inventory(loader: *@import("../surface.zig").Loader, scope: u32, requested: u32, fallbacks: []const u32) !Inventory {
    const defaults = try backgrounds(loader.arena, scope, 0, false);
    var ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var best: ?u32 = null;
    var distance: u64 = std.math.maxInt(u64);
    for (loader.entries) |*entry| {
        if (!std.ascii.endsWithIgnoreCase(entry.name, ".png")) continue;
        if (!try loader.regularImage(entry)) continue;
        const stem = entry.name[0 .. entry.name.len - 4];
        for (defaults) |name| {
            const prefix = name[0 .. name.len - "0.png".len];
            if (!std.ascii.startsWithIgnoreCase(stem, prefix)) continue;
            const id = bodyNumber(stem[prefix.len..]) orelse continue;
            try ids.put(loader.arena, id, {});
            if (best == 0) break;
            const delta = @abs(@as(i64, id) - requested);
            if (id == 0 or delta < distance or (delta == distance and id < best.?)) {
                best = id;
                distance = delta;
            }
            break;
        }
    }
    // Resolve a whole pair before trying the next ID. Directional layout can
    // still flip a complete pair; a lone reverse image is usable on either side.
    const selected = if (ids.contains(requested)) requested else if (ids.contains(requested ^ 1)) requested ^ 1 else candidate: {
        for (fallbacks) |id| {
            if (ids.contains(id)) break :candidate id;
            if (ids.contains(id ^ 1)) break :candidate id ^ 1;
        }
        break :candidate best;
    };
    return .{ .count = ids.count(), .selected = selected };
}

fn checkedStem(raw: Bytes, suffix_len: usize) !Bytes {
    const stem = if (std.ascii.endsWithIgnoreCase(raw, ".png")) raw[0 .. raw.len - 4] else raw;
    if (stem.len > 4096 - suffix_len or std.mem.findAny(u8, stem, ":\x00") != null or
        std.mem.find(u8, stem, "..") != null) return error.UnsafeBalloonPath;

    // Both separators are meaningful to the loader on every platform.
    var components = std.mem.splitAny(u8, stem, "/\\");
    while (components.next()) |component| {
        if (std.mem.eql(u8, component, ".") and components.peek() != null) continue;
        if (component.len == 0 or component[component.len - 1] == ' ' or component[component.len - 1] == '.')
            return error.UnsafeBalloonPath;
    }
    return stem;
}

/// A local filename replaces the actor-specific default. The global name
/// is consulted only after that candidate, not inherited as a local value.
pub fn parts(arena: Allocator, fields: *const m.Fields, scope: u32, part: m.Part, frame: u32) ![]const Bytes {
    const asset: struct { key: Bytes, prefix: Bytes } = switch (part) {
        .arrow_up, .arrow_down => .{ .key = "arrow.filename", .prefix = "arrow" },
        .marker => .{ .key = "marker.filename", .prefix = "marker" },
        .online => .{ .key = "onlinemarker.filename", .prefix = "online" },
        .sstp => .{ .key = "sstpmarker.filename", .prefix = "sstp" },
        .wait => .{ .key = "clickwaitmarker.filename", .prefix = "clickwait" },
        .ok_up => return &.{"ok_up.png"},
        .ok_down => return &.{"ok_down.png"},
        .cancel_up => return &.{"cancel_up.png"},
        .cancel_down => return &.{"cancel_down.png"},
        .mode_up => return &.{"mode_up.png"},
        .mode_down => return &.{"mode_down.png"},
    };
    var frame_buf: [14]u8 = undefined;
    const suffix: Bytes = switch (part) {
        .arrow_up => "0.png",
        .arrow_down => "1.png",
        .online => std.fmt.bufPrint(&frame_buf, "{d}.png", .{frame}) catch unreachable,
        else => ".png",
    };
    const longest = if (part == .sstp) "_new.png".len else suffix.len;
    const common = try checkedStem(fields.base.get(asset.key) orelse asset.prefix, longest);
    var buf: [32]u8 = undefined;
    const local: ?Bytes = if (fields.local.get(asset.key)) |value|
        try checkedStem(value, longest)
    else if (scope == 0 and (part == .online or part == .sstp))
        null
    else
        actorStem(&buf, asset.prefix, scope);

    var names = std.ArrayList(Bytes).initBuffer(try arena.alloc(Bytes, 4));
    const stems = [_]Bytes{ local orelse common, common };
    const first: usize = @intFromBool(std.ascii.eqlIgnoreCase(stems[0], common));
    for (stems[first..]) |stem| {
        if (part == .sstp) names.appendAssumeCapacity(try std.fmt.allocPrint(arena, "{s}_new.png", .{stem}));
        names.appendAssumeCapacity(try std.mem.concat(arena, u8, &.{ stem, suffix }));
    }
    // Before marker.png the inline marker shared the sender icon.
    if (part == .marker and !std.ascii.eqlIgnoreCase(stems[0], "sstp") and !std.ascii.eqlIgnoreCase(common, "sstp"))
        names.appendAssumeCapacity("sstp.png");
    return names.items;
}

fn expectNames(expected: []const Bytes, actual: []const Bytes) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "body fallback preserves the exact side and ID across actors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectNames(&.{"balloons4.png"}, try backgrounds(a, 0, 4, false));
    try expectNames(&.{ "balloonk5.png", "balloons5.png" }, try backgrounds(a, 1, 5, false));
    try expectNames(&.{ "balloonp2def6.png", "balloonk6.png", "balloons6.png" }, try backgrounds(a, 2, 6, false));
    try expectNames(&.{ "balloonp12def11.png", "balloonk11.png", "balloons11.png" }, try backgrounds(a, 12, 11, false));
}

test "input windows are not body IDs; only textarea can fall back to the speaker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const windows = [_]Bytes{ "balloonc0.png", "balloonc1.png", "balloonc2.png", "balloonc3.png", "balloonc4.png" };
    for (windows, 0..) |window, id| try expectNames(&.{window}, try backgrounds(a, 2, @intCast(id), true));
    try expectNames(&.{ "balloonc5.png", "balloonp2def0.png", "balloonk0.png", "balloons0.png" }, try backgrounds(a, 2, 5, true));
    try std.testing.expectError(error.InvalidBalloonInput, backgrounds(a, 0, 6, true));
    try std.testing.expectError(error.InvalidBalloonInput, backgrounds(a, 0, std.math.maxInt(u32), true));
}

test "actor-specific overlays fall back to common names, not another actor or frame" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fields: m.Fields = .{};
    try expectNames(&.{ "arrows0.png", "arrow0.png" }, try parts(a, &fields, 0, .arrow_up, 8));
    try expectNames(&.{ "arrowk1.png", "arrow1.png" }, try parts(a, &fields, 1, .arrow_down, 8));
    try expectNames(&.{ "arrowp2def0.png", "arrow0.png" }, try parts(a, &fields, 2, .arrow_up, 0));
    try expectNames(&.{ "markers.png", "marker.png", "sstp.png" }, try parts(a, &fields, 0, .marker, 0));
    try expectNames(&.{ "markerk.png", "marker.png", "sstp.png" }, try parts(a, &fields, 1, .marker, 0));
    try expectNames(&.{ "markerp2def.png", "marker.png", "sstp.png" }, try parts(a, &fields, 2, .marker, 0));
    try expectNames(&.{ "clickwaits.png", "clickwait.png" }, try parts(a, &fields, 0, .wait, 0));
    try expectNames(&.{ "clickwaitk.png", "clickwait.png" }, try parts(a, &fields, 1, .wait, 0));
    try expectNames(&.{ "clickwaitp2def.png", "clickwait.png" }, try parts(a, &fields, 2, .wait, 0));
    try expectNames(&.{"online0.png"}, try parts(a, &fields, 0, .online, 0));
    try expectNames(&.{ "onlinek1.png", "online1.png" }, try parts(a, &fields, 1, .online, 1));
    try expectNames(&.{ "onlinep2def23.png", "online23.png" }, try parts(a, &fields, 2, .online, 23));
    try expectNames(&.{ "sstp_new.png", "sstp.png" }, try parts(a, &fields, 0, .sstp, 0));
    try expectNames(&.{ "sstpk_new.png", "sstpk.png", "sstp_new.png", "sstp.png" }, try parts(a, &fields, 1, .sstp, 0));
    try expectNames(&.{ "sstpp2def_new.png", "sstpp2def.png", "sstp_new.png", "sstp.png" }, try parts(a, &fields, 2, .sstp, 0));
}

test "each input button has distinct pressed and released assets" {
    const a = std.testing.allocator;
    const fields: m.Fields = .{};
    try expectNames(&.{"ok_up.png"}, try parts(a, &fields, 1, .ok_up, 0));
    try expectNames(&.{"ok_down.png"}, try parts(a, &fields, 1, .ok_down, 0));
    try expectNames(&.{"cancel_up.png"}, try parts(a, &fields, 1, .cancel_up, 0));
    try expectNames(&.{"cancel_down.png"}, try parts(a, &fields, 1, .cancel_down, 0));
    try expectNames(&.{"mode_up.png"}, try parts(a, &fields, 1, .mode_up, 0));
    try expectNames(&.{"mode_down.png"}, try parts(a, &fields, 1, .mode_down, 0));
}

test "per-image filename replaces the scoped name, global filename only replaces the common name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fields: m.Fields = .{};
    try fields.base.put(a, "arrow.filename", "./ui\\scroll");
    try fields.local.put(a, "onlinemarker.filename", "pulse");
    try fields.base.put(a, "onlinemarker.filename", "wave");
    try fields.local.put(a, "marker.filename", "画像/点.png");
    try fields.base.put(a, "marker.filename", "bullet");
    try fields.local.put(a, "clickwaitmarker.filename", "pause");
    try fields.base.put(a, "clickwaitmarker.filename", "pause");
    try fields.local.put(a, "sstpmarker.filename", "message");
    try fields.base.put(a, "sstpmarker.filename", "mail");
    try expectNames(&.{ "arrowk1.png", "./ui\\scroll1.png" }, try parts(a, &fields, 1, .arrow_down, 0));
    try expectNames(&.{ "pulse19.png", "wave19.png" }, try parts(a, &fields, 0, .online, 19));
    try expectNames(&.{ "画像/点.png", "bullet.png", "sstp.png" }, try parts(a, &fields, 3, .marker, 0));
    try expectNames(&.{"pause.png"}, try parts(a, &fields, 2, .wait, 0));
    try expectNames(&.{ "message_new.png", "message.png", "mail_new.png", "mail.png" }, try parts(a, &fields, 0, .sstp, 0));
}

test "neither local nor common asset names can escape the balloon directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Bytes{ "../x", "a/../x", "..\\x", "a\\..\\x", "/x", "\\x", "C:\\x", "C:x", "\\\\host\\x", "x\x00y", "..", "a/.. /x", "x:stream" }) |unsafe| {
        var fields: m.Fields = .{};
        try fields.local.put(a, "arrow.filename", unsafe);
        try fields.base.put(a, "marker.filename", unsafe);
        try std.testing.expectError(error.UnsafeBalloonPath, parts(a, &fields, 0, .arrow_down, 0));
        try std.testing.expectError(error.UnsafeBalloonPath, parts(a, &fields, 1, .marker, 0));
    }
}
