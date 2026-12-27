const std = @import("std");
const model = @import("model.zig");
const t = @import("../live_types.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const eq = std.ascii.eqlIgnoreCase;
const max_groups = 65536;

fn trim(text: Bytes) Bytes {
    return std.mem.trim(u8, text, " \t");
}

fn number(text: Bytes) ?u32 {
    for (text) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseUnsigned(u32, text, 10) catch null;
}

fn matchesScope(name: Bytes, scope: u32) bool {
    return switch (scope) {
        0 => eq(name, "sakura"),
        1 => eq(name, "kero"),
        else => std.ascii.startsWithIgnoreCase(name, "char") and number(name[4..]) == scope,
    };
}

/// Surface reference coordinates are per-axis image offsets. These do not
/// specify where the user parked the character on the desktop.
pub const SurfaceBase = struct {
    x: ?i32 = null,
    y: ?i32 = null,

    pub fn resolve(ghost: Bytes, shell: Bytes, scope: u32) SurfaceBase {
        var base: SurfaceBase = .{};
        for ([_]Bytes{ ghost, shell }) |descriptor| {
            const text = std.mem.cutPrefix(u8, descriptor, "\xef\xbb\xbf") orelse descriptor;
            var lines = std.mem.tokenizeAny(u8, text, "\r\n");
            while (lines.next()) |line| {
                const raw, const value = std.mem.cutScalar(u8, line, ',') orelse continue;
                const prefix, const key = std.mem.cutScalar(u8, trim(raw), '.') orelse continue;
                if (!matchesScope(prefix, scope)) continue;
                const axis = if (eq(key, "defaultx")) &base.x else if (eq(key, "defaulty")) &base.y else continue;
                axis.* = std.fmt.parseInt(i32, trim(value), 10) catch continue;
            }
        }
        return base;
    }
};

/// A missing key inherits the lower-priority descriptor. An explicit
/// unsupported mode (including osuwari with options) instead selects auto.
pub fn desktopAlignment(descriptor: Bytes, scope: u32, source: enum { ghost, shell }) ?t.DesktopAlignment {
    const field = "seriko.alignmenttodesktop";
    const text = std.mem.cutPrefix(u8, descriptor, "\xef\xbb\xbf") orelse descriptor;
    var global: ?Bytes = null;
    var scoped: ?Bytes = null;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const raw, const value = std.mem.cutScalar(u8, line, ',') orelse continue;
        const key = trim(raw);
        if (eq(key, field)) {
            global = value;
            // A Shell-wide declaration replaces earlier per-character
            // declarations, including those inherited from the Ghost.
            if (source == .shell) scoped = null;
        } else {
            const prefix, const rest = std.mem.cutScalar(u8, key, '.') orelse continue;
            if (eq(rest, field) and matchesScope(prefix, scope)) scoped = value;
        }
    }
    const mode = trim(scoped orelse global orelse return null);
    return alignment(mode) orelse .auto;
}

pub fn alignment(mode: Bytes) ?t.DesktopAlignment {
    if (eq(mode, "top")) return .top;
    if (eq(mode, "bottom")) return .bottom;
    if (eq(mode, "left")) return .left;
    if (eq(mode, "right")) return .right;
    if (eq(mode, "free")) return .free;
    return null;
}

/// Resource coordinates are desktop pixels. Resolve the image base only
/// when the scaled bitmap exists, never from a temporary Balloon rectangle.
pub const DefaultPosition = struct {
    x: ?Axis = null,
    y: ?Axis = null,

    const Axis = struct {
        coordinate: i32,
        base: bool,
    };

    fn readAxis(a: Allocator, dispatcher: t.Dispatcher, prefix: Bytes, external: bool, base: Bytes, edge: Bytes) !?Axis {
        var buf: [32]u8 = undefined;
        for ([_]Bytes{ base, edge }, 0..) |key, i| {
            const id = std.fmt.bufPrint(&buf, "{s}.{s}", .{ prefix, key }) catch unreachable;
            const answer = try dispatcher.send(a, .{ .id = id, .external = external });
            const value = trim(answer.value orelse continue);
            const coordinate = std.fmt.parseInt(i32, value, 10) catch continue;
            return .{ .coordinate = coordinate, .base = i == 0 };
        }
        return null;
    }

    pub fn load(a: Allocator, dispatcher: t.Dispatcher, scope: u32, external: bool) !DefaultPosition {
        var buf: [14]u8 = undefined;
        const prefix = switch (scope) {
            0 => "sakura",
            1 => "kero",
            else => std.fmt.bufPrint(&buf, "char{d}", .{scope}) catch unreachable,
        };
        return .{
            .x = try readAxis(a, dispatcher, prefix, external, "defaultx", "defaultleft"),
            .y = try readAxis(a, dispatcher, prefix, external, "defaulty", "defaulttop"),
        };
    }

    pub fn corner(self: DefaultPosition, bitmap: model.Bitmap, surface_base: ?t.Point, mode: t.DesktopAlignment, fallback: t.Point) t.Point {
        const base = surface_base orelse t.Point{ .x = @intCast(bitmap.width / 2), .y = @intCast(bitmap.height) };
        var pos = fallback;
        if (self.x) |x| {
            if (mode != .left and mode != .right)
                pos.x = x.coordinate -| (if (x.base) base.x else 0);
        }
        if (self.y) |y| {
            if (mode == .free or (y.base and (mode == .left or mode == .right)))
                pos.y = y.coordinate -| (if (y.base) base.y else 0);
        }
        return pos;
    }
};

const Group = struct {
    category: ?Bytes = null,
    enabled: bool = false,
    extra: std.ArrayList(u32) = .empty,
};

const Category = struct {
    multiple: bool = false,
    required: bool = false,
    chosen: ?u32 = null,
    fallback: ?u32 = null,
};

const Ids = std.array_hash_map.Auto(u32, void);

/// Collect just the requested scope while the loader reads descript.txt.
/// Bindgroup IDs are global to that scope, including nested dress layers.
pub const Bindings = struct {
    groups: std.array_hash_map.Auto(u32, Group) = .empty,
    categories: std.StringHashMapUnmanaged(Category) = .empty,
    edges: usize = 0,

    fn category(self: *Bindings, arena: Allocator, key: Bytes) !*Category {
        const item = try self.categories.getOrPut(arena, key);
        if (self.categories.count() > max_groups) return error.TooManyBindGroups;
        if (!item.found_existing) item.value_ptr.* = .{};
        return item.value_ptr;
    }

    pub fn read(self: *Bindings, arena: Allocator, scope: u32, key: Bytes, value: Bytes) !void {
        var fields = std.mem.splitScalar(u8, key, '.');
        if (!matchesScope(fields.first(), scope)) return;
        const tag = fields.next() orelse return;
        const property = fields.next() orelse return;
        if (fields.next() != null) return;

        var params = std.mem.splitScalar(u8, value, ',');
        if (std.ascii.startsWithIgnoreCase(tag, "bindoption") and eq(property, "group")) {
            // Unnumbered bindoption.group also occurs in SSP shells.
            const index = tag["bindoption".len..];
            if (index.len != 0 and number(index) == null) return;
            const name = trim(params.first());
            if (name.len == 0) return;
            var options = std.mem.tokenizeAny(u8, params.next() orelse return, "+ \t");
            const rules = try self.category(arena, name);
            while (options.next()) |option| {
                if (eq(option, "multiple")) rules.multiple = true;
                if (eq(option, "mustselect")) rules.required = true;
            }
            return;
        }
        if (!std.ascii.startsWithIgnoreCase(tag, "bindgroup")) return;
        const id = number(tag["bindgroup".len..]) orelse return;
        const item = try self.groups.getOrPut(arena, id);
        if (self.groups.count() > max_groups) return error.TooManyBindGroups;
        if (!item.found_existing) item.value_ptr.* = .{};
        const group = item.value_ptr;
        if (eq(property, "name")) {
            const name = trim(params.first());
            const part = trim(params.next() orelse return);
            if (name.len == 0 or part.len == 0) return;
            _ = try self.category(arena, name);
            group.category = name;
        } else if (eq(property, "default")) {
            group.enabled = eq(value, "1") or eq(value, "true");
        } else if (eq(property, "addid")) {
            while (params.next()) |param| {
                const child = number(trim(param)) orelse continue;
                if (self.edges == max_groups) return error.TooManyBindGroups;
                self.edges += 1;
                try group.extra.append(arena, child);
            }
        }
    }

    fn choose(self: *Bindings, arena: Allocator, active: *Ids, id: u32) !void {
        if (self.groups.getPtr(id)) |group| {
            if (group.category) |name| {
                const rules = self.categories.getPtr(name).?;
                if (!rules.multiple) {
                    if (rules.chosen) |old| _ = active.swapRemove(old);
                }
                rules.chosen = id;
            }
        }
        try active.put(arena, id, {});
    }

    pub fn select(self: *Bindings, arena: Allocator, selection: model.Selection) !model.Selection {
        if (self.groups.count() == 0 and selection.unbinds.len == 0) return selection;
        var disabled: std.AutoHashMapUnmanaged(u32, void) = .empty;
        for (selection.unbinds) |id| try disabled.put(arena, id, {});

        var active: Ids = .empty;
        if (selection.defaults) {
            for (self.groups.keys(), self.groups.values()) |id, group| {
                if (disabled.contains(id)) continue;
                if (group.category) |name| {
                    const rules = self.categories.getPtr(name).?;
                    if (rules.required) rules.fallback = @min(id, rules.fallback orelse id);
                }
                if (group.enabled) try self.choose(arena, &active, id);
            }
        }
        for (selection.binds) |id| {
            if (!disabled.contains(id)) try self.choose(arena, &active, id);
        }
        if (selection.defaults) {
            var iter = self.categories.valueIterator();
            while (iter.next()) |rules| {
                if (rules.chosen == null) {
                    if (rules.fallback) |id| try active.put(arena, id, {});
                }
            }
        }

        // Expand only surviving choices. The insertion-ordered set is also
        // the work queue: shared dependencies and cycles are visited once.
        var cursor: usize = 0;
        while (cursor < active.count()) : (cursor += 1) {
            const group = self.groups.getPtr(active.keys()[cursor]) orelse continue;
            for (group.extra.items) |child| {
                if (!disabled.contains(child)) try active.put(arena, child, {});
            }
        }
        var result = selection;
        result.binds = active.keys();
        return result;
    }
};

const testing = std.testing;

fn expectBinds(descript: Bytes, selection: model.Selection, expected: []const u32) !void {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var bindings: Bindings = .{};
    var lines = std.mem.tokenizeAny(u8, descript, "\r\n");
    while (lines.next()) |line| {
        const comma = std.mem.findScalar(u8, line, ',').?;
        try bindings.read(a, selection.scope, line[0..comma], line[comma + 1 ..]);
    }
    const actual = try bindings.select(a, selection);
    try testing.expectEqual(expected.len, actual.binds.len);
    for (expected) |id| try testing.expect(std.mem.findScalar(u32, actual.binds, id) != null);
    try testing.expectEqualSlices(model.Frame, selection.frames, actual.frames);
}

test "shell loader limits default groups to the selected character and keeps explicit frames" {
    const text =
        \\sakura.bindgroup5.default,1
        \\sakura.bindgroup5.name,Outerwear,Coat
        \\kero.bindgroup5.default,0
        \\kero.bindgroup2.name,Feet,Shoes
        \\kero.bindgroup2.default,1
        \\char12.bindgroup99.name,Crown,Leaf
        \\char12.bindgroup99.default,1
        \\char2.bindgroup6.default,1
        \\char12.bindgroup1.default,0
    ;
    try expectBinds(text, .{ .frames = &.{.{ .animation = 15, .pattern = 9 }} }, &.{5});
    try expectBinds(text, .{ .scope = 1 }, &.{2});
    try expectBinds(text, .{ .scope = 12 }, &.{99});
    try expectBinds(text, .{ .scope = 2 }, &.{6});
    try expectBinds(text, .{ .scope = 3 }, &.{});
}

test "shell loader respects exclusive categories, multiple options and required fallback after unbind" {
    const text =
        \\sakura.bindgroup50.name,布,Striped,swatch.png
        \\sakura.bindgroup50.default,1
        \\sakura.bindgroup51.name,布,Plain
        \\sakura.bindgroup3.name,Pin,Gold
        \\sakura.bindgroup3.default,1
        \\sakura.bindgroup4.name,Pin,Blue
        \\sakura.bindgroup7.name,Hat,Round
        \\sakura.bindgroup6.name,Hat,Tall
        \\sakura.bindoption.group, Pin , multiple + mustselect
        \\sakura.bindoption44.group,Hat,mustselect
    ;
    try expectBinds(text, .{}, &.{ 50, 3, 6 });
    try expectBinds(text, .{ .binds = &.{ 51, 4 } }, &.{ 51, 3, 4, 6 });
    try expectBinds(text, .{ .binds = &.{ 51, 50, 4 }, .unbinds = &.{ 6, 3 } }, &.{ 50, 4, 7 });
    try expectBinds(text, .{ .unbinds = &.{ 3, 50 } }, &.{ 4, 6 });
    try expectBinds(text, .{ .defaults = false, .binds = &.{ 51, 50 } }, &.{50});
    try expectBinds(text, .{ .defaults = false }, &.{});
}

test "shell loader expands addid once across shared roots and cycles but never through disabled groups" {
    const text =
        \\sakura.bindgroup1.default,1
        \\sakura.bindgroup1.addid,2, 3
        \\sakura.bindgroup1.addid,4
        \\sakura.bindgroup2.addid,5
        \\sakura.bindgroup5.addid,2,6
        \\sakura.bindgroup7.default,1
        \\sakura.bindgroup7.addid,5
        \\kero.bindgroup7.addid,99
    ;
    try expectBinds(text, .{}, &.{ 1, 2, 3, 4, 5, 6, 7 });
    try expectBinds(text, .{ .unbinds = &.{1} }, &.{ 7, 5, 2, 6 });
    try expectBinds(text, .{ .unbinds = &.{ 1, 7 } }, &.{});
    try expectBinds(text, .{ .defaults = false, .binds = &.{ 1, 1, 8 }, .unbinds = &.{ 5, 8 } }, &.{ 1, 2, 3, 4 });
}
