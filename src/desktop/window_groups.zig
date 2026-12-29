const std = @import("std");
const t = @import("../live_types.zig");
const testing = std.testing;
const is = std.ascii.eqlIgnoreCase;

fn trim(value: t.Bytes) t.Bytes {
    return std.mem.trim(u8, value, " \t");
}

/// Scope numbers are sparse. Bound storage by the resident's scope budget,
/// not by the largest ID. Each set of disjoint groups needs only one array.
pub const Table = struct {
    ids: [t.max_scopes]u32 = @splat(0),
    ends: [t.max_scopes / 2]u8 = @splat(0),
    count: u8 = 0,

    fn len(self: *const Table) usize {
        return if (self.count == 0) 0 else self.ends[self.count - 1];
    }

    pub fn group(self: *const Table, index: usize) []const u32 {
        return self.ids[if (index == 0) 0 else self.ends[index - 1]..self.ends[index]];
    }

    pub fn members(self: *const Table, scope: u32) []const u32 {
        for (0..self.count) |i| {
            const ids = self.group(i);
            if (std.mem.findScalar(u32, ids, scope) != null) return ids;
        }
        return &.{};
    }

    fn append(self: *Table, ids: []const u32) bool {
        const start = self.len();
        if (ids.len < 2 or ids.len > self.ids.len - start) return false;
        for (ids, 0..) |id, i| {
            if (self.members(id).len != 0 or std.mem.findScalar(u32, ids[0..i], id) != null) return false;
        }
        @memcpy(self.ids[start..][0..ids.len], ids);
        self.ends[self.count] = @intCast(start + ids.len);
        self.count += 1;
        return true;
    }

    fn parse(self: *Table, values: []const t.Bytes, defaults: *const Table) bool {
        var ids: [t.max_scopes]u32 = undefined;
        if (values.len > ids.len - defaults.len()) return false;
        for (values, 0..) |raw, i| {
            const value = trim(raw);
            for (value) |c| if (!std.ascii.isDigit(c)) return false;
            ids[i] = std.fmt.parseUnsigned(u32, value, 10) catch return false;
            if (defaults.members(ids[i]).len != 0) return false;
        }
        return self.append(ids[0..values.len]);
    }

    /// Substitute just the slots in this group, in reverse stacking order.
    /// Each slot is the first of a sorted Shell/Balloon pair.
    pub fn mappingIndex(self: *const Table, frames: []const t.Frame, index: usize) usize {
        const ids = self.members(frames[index].id.scope);
        if (ids.len == 0) return index;
        var rank: usize = 0;
        for (ids) |scope| {
            if (scope < frames[index].id.scope) rank += 1;
        }
        const target = ids[ids.len - 1 - rank];
        for (frames, 0..) |*frame, i| {
            if (frame.id.scope == target and frame.id.part == .shell) return i;
        }
        return index;
    }

    // Raising goes back to front; lowering must reverse both the pair
    // order and its members so each Balloon stays above its Shell.
    pub fn speechIndex(self: *const Table, frames: []const t.Frame, direction: t.SpeechOrder, i: usize) usize {
        const slot = if (direction == .front) i else frames.len - 1 - i;
        return self.mappingIndex(frames, slot & ~@as(usize, 1)) + slot % 2;
    }

    fn inherit(self: *Table, defaults: *const Table) void {
        for (0..defaults.count) |i| _ = self.append(defaults.group(i));
    }
};

pub const Groups = struct {
    sticky: Table = .{},
    zorder: Table = .{},

    pub fn descriptor(text: t.Bytes) Groups {
        var result: Groups = .{};
        var lines = std.mem.tokenizeAny(u8, std.mem.cutPrefix(u8, text, "\xef\xbb\xbf") orelse text, "\r\n");
        while (lines.next()) |line| {
            var fields = std.mem.splitScalar(u8, line, ',');
            const key = trim(fields.first());
            const table = if (is(key, "seriko.zorder")) &result.zorder else if (is(key, "seriko.sticky-window")) &result.sticky else continue;
            var values: [t.max_scopes]t.Bytes = undefined;
            var n: usize = 0;
            while (fields.next()) |field| {
                if (n == values.len) break;
                values[n] = field;
                n += 1;
            } else _ = table.parse(values[0..n], &.{});
        }
        return result;
    }

    /// Script declarations survive a Shell change. A conflicting declaration
    /// from the new Shell is suppressed as a whole until the next reset.
    pub fn resolve(self: *const Groups, defaults: *const Groups) Groups {
        var result = self.*;
        result.sticky.inherit(&defaults.sticky);
        result.zorder.inherit(&defaults.zorder);
        return result;
    }

    pub fn command(self: *Groups, defaults: *const Groups, args: []const t.Bytes) bool {
        if (args.len < 2) return false;
        const sticky = is(args[1], "sticky-window");
        if (!sticky and !is(args[1], "zorder")) return false;
        const table = if (sticky) &self.sticky else &self.zorder;
        if (is(args[0], "reset")) {
            if (args.len != 2) return false;
            table.* = .{};
            return true;
        }
        if (!is(args[0], "set")) return false;
        const current = self.resolve(defaults);
        return table.parse(args[2..], if (sticky) &current.sticky else &current.zorder);
    }
};

/// A plan contains only visible Shell windows, in front-to-back order.
/// Keep native slot/handle order unchanged. Reassert on activation, but never
/// issue restacks on every glyph, motion sample or idle tick.
pub const Plan = struct {
    order: Table,
    raise: ?u32 = null,
};

pub const Stack = struct {
    visible: Table = .{},
    recent: ?u32 = null,
    refresh: bool = false,

    fn shown(frames: []const t.Frame, id: u32) bool {
        for (frames) |*frame| {
            if (frame.id.scope == id and frame.id.part == .shell) return frame.bitmap != null;
        }
        return false;
    }

    pub fn sync(self: *Stack, input: t.Input, update: *const t.Update) ?Plan {
        var needed = self.refresh or update.activate or update.topmost != null or input.kind == .restore;
        self.refresh = false;
        if (input.kind == .down or input.kind == .double_click) {
            self.recent = input.window.scope;
            needed = self.visible.members(input.window.scope).len != 0;
        }
        if (update.zorder) |order| {
            var next: Table = .{};
            for (0..order.count) |i| {
                var ids: [t.max_scopes]u32 = undefined;
                var n: usize = 0;
                for (order.group(i)) |id| {
                    if (!shown(update.frames.?, id)) continue;
                    ids[n] = id;
                    n += 1;
                }
                _ = next.append(ids[0..n]);
            }
            if (!std.meta.eql(next, self.visible)) {
                // After a reset the most recently operated Shell must also
                // clear unrelated groups. Raise it once, without a new rule.
                var plan = Plan{ .order = next };
                if (self.recent) |id| {
                    if (self.visible.members(id).len != 0 and order.members(id).len == 0 and shown(update.frames.?, id))
                        plan.raise = id;
                }
                self.visible = next;
                return if (next.count == 0 and plan.raise == null) null else plan;
            }
        }
        return if (needed and self.visible.count > 0) .{ .order = self.visible } else null;
    }
};

test "window groups are independent, transactional and restore shell declarations" {
    const defaults = Groups.descriptor("\xef\xbb\xbfseriko.zorder,1,0\r\nseriko.sticky-window, 0, 2\nseriko.sticky-window,12,23\n");
    var script: Groups = .{};
    try testing.expect(script.command(&defaults, &.{ "set", "sticky-window", "1", "4294967295" }));
    try testing.expect(!script.command(&defaults, &.{ "set", "sticky-window", "8", "8" }));
    try testing.expect(!script.command(&defaults, &.{ "set", "sticky-window", "8", "0" }));
    try testing.expect(!script.command(&defaults, &.{ "set", "sticky-window", "8", "1" }));
    try testing.expect(!script.command(&defaults, &.{ "set", "sticky-window", "8", "-1" }));
    try testing.expect(script.command(&defaults, &.{ "set", "sticky-window", "8", "9" }));
    try testing.expect(script.command(&defaults, &.{ "set", "zorder", "8", "2" }));
    var state = script.resolve(&defaults);
    try testing.expectEqualSlices(u32, &.{ 1, 4294967295 }, state.sticky.members(1));
    try testing.expectEqualSlices(u32, &.{ 0, 2 }, state.sticky.members(2));
    try testing.expectEqualSlices(u32, &.{ 8, 2 }, state.zorder.members(2));
    try testing.expect(script.command(&defaults, &.{ "reset", "sticky-window" }));
    state = script.resolve(&defaults);
    try testing.expectEqualSlices(u32, &.{ 12, 23 }, state.sticky.members(12));
    try testing.expectEqualSlices(u32, &.{}, state.sticky.members(1));
    try testing.expectEqualSlices(u32, &.{ 8, 2 }, state.zorder.members(2));
    try testing.expect(script.command(&defaults, &.{ "reset", "zorder" }));
    state = script.resolve(&defaults);
    try testing.expectEqualSlices(u32, &.{ 1, 0 }, state.zorder.members(0));
    try testing.expectEqualSlices(u32, &.{}, state.zorder.members(8));
}

test "Wayland maps grouped pairs back to front without displacing a third party" {
    const configured = Groups.descriptor("seriko.zorder,0,42\n");
    const frames = [_]t.Frame{
        .{ .id = .{} },              .{ .id = .{ .part = .balloon } },
        .{ .id = .{ .scope = 2 } },  .{ .id = .{ .scope = 2, .part = .balloon } },
        .{ .id = .{ .scope = 42 } }, .{ .id = .{ .scope = 42, .part = .balloon } },
    };
    try testing.expectEqual(4, configured.zorder.mappingIndex(&frames, 0));
    try testing.expectEqual(2, configured.zorder.mappingIndex(&frames, 2));
    try testing.expectEqual(0, configured.zorder.mappingIndex(&frames, 4));
}

test "speech foreground preserves group and balloon order when raising and lowering" {
    const groups = Groups.descriptor("seriko.zorder,0,42\n");
    const frames = [_]t.Frame{
        .{ .id = .{} },              .{ .id = .{ .part = .balloon } },
        .{ .id = .{ .scope = 2 } },  .{ .id = .{ .scope = 2, .part = .balloon } },
        .{ .id = .{ .scope = 42 } }, .{ .id = .{ .scope = 42, .part = .balloon } },
    };
    for ([_]usize{ 4, 5, 2, 3, 0, 1 }, 0..) |expected, i| {
        try testing.expectEqual(expected, groups.zorder.speechIndex(&frames, .front, i));
        try testing.expectEqual(expected, groups.zorder.speechIndex(&frames, .back, frames.len - i - 1));
    }
}

test "native stacking skips missing members, enforces independent orders and releases the last click" {
    const configured = Groups.descriptor("seriko.zorder,0,42,1\nseriko.zorder,3,2\n");
    const defaults = Groups.descriptor("seriko.zorder,3,2\n");
    var stack: Stack = .{};
    const image = @import("../surface/model.zig").Bitmap{ .width = 1, .height = 1, .pixels = &.{} };
    var frames = [_]t.Frame{ .{ .id = .{}, .bitmap = image }, .{ .id = .{ .scope = 1 }, .bitmap = image }, .{ .id = .{ .scope = 2 }, .bitmap = image }, .{ .id = .{ .scope = 3 }, .bitmap = image }, .{ .id = .{ .scope = 42, .part = .balloon }, .bitmap = image } };
    const tick = t.Input{ .kind = .tick };
    var update = t.Update{ .frames = &frames, .repaint = true, .zorder = &configured.zorder };
    var plan = stack.sync(tick, &update).?;
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, plan.order.members(0));
    try testing.expectEqualSlices(u32, &.{ 3, 2 }, plan.order.members(2));
    try testing.expectEqual(null, plan.raise);
    try testing.expect(stack.sync(tick, &update) == null);
    frames[4].id.part = .shell;
    plan = stack.sync(tick, &update).?;
    try testing.expectEqualSlices(u32, &.{ 0, 42, 1 }, plan.order.members(1));
    plan = stack.sync(.{ .kind = .down, .window = .{ .scope = 1 } }, &.{}).?;
    try testing.expectEqualSlices(u32, &.{ 0, 42, 1 }, plan.order.members(1));
    try testing.expectEqual(null, plan.raise);
    update.zorder = &defaults.zorder;
    plan = stack.sync(tick, &update).?;
    try testing.expectEqualSlices(u32, &.{}, plan.order.members(1));
    try testing.expectEqualSlices(u32, &.{ 3, 2 }, plan.order.members(2));
    // The last operated Shell must move above *both* groups, once.
    try testing.expectEqual(1, plan.raise.?);
    try testing.expect(stack.sync(tick, &update) == null);
    try testing.expect(stack.sync(.{ .kind = .down, .window = .{ .scope = 1 } }, &.{}) == null);
    // Releasing the only remaining group still raises its last selected
    // member, even if already in front of its own group.
    _ = stack.sync(.{ .kind = .down, .window = .{ .scope = 3 } }, &.{});
    update.zorder = &.{};
    plan = stack.sync(tick, &update).?;
    try testing.expectEqual(3, plan.raise.?);
    try testing.expectEqual(0, plan.order.count);
    try testing.expect(stack.sync(tick, &update) == null);
}
