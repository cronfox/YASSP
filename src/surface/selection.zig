//! A selection belongs to one scope, not to a talk. Freeze the render request
//! at the command itself, even when another pose precedes the first UI tick.
const std = @import("std");
const t = @import("../live_types.zig");
const Stage = @import("../stage.zig").Stage;
const sm = @import("model.zig");
const Arena = std.heap.ArenaAllocator;
const Allocator = std.mem.Allocator;

fn normalize(p: t.Point, q: t.Point) ?sm.Clip {
    if (p.x == q.x or p.y == q.y) return null;
    return .{ .left = @min(p.x, q.x), .top = @min(p.y, q.y), .right = @max(p.x, q.x), .bottom = @max(p.y, q.y) };
}

fn event(a: Allocator, scope: u32, id: t.Bytes, value: ?t.Bytes) !t.Event {
    const refs = try a.alloc(?t.Bytes, if (value == null) 2 else 3);
    refs[0] = try std.fmt.allocPrint(a, "{d}", .{scope});
    refs[1] = "rect";
    if (value) |v| refs[2] = v;
    return .{ .id = id, .refs = refs };
}

const Selection = struct {
    memory: Arena,
    pose: i32,
    layers: sm.Selection,
    view: t.ShellSelection,
    drag: ?struct { anchor: t.Point, previous: ?sm.Clip } = null,

    fn init(stage: *Stage, scope: u32, epoch: u64) !Selection {
        var memory = Arena.init(stage.bridge.gpa);
        errdefer memory.deinit();
        const a = memory.allocator();
        const retained = stage.player.shell_lock != .unlocked and stage.bridge.selection_source.pin(stage.bridge.io, scope, epoch);
        var actor = t.Actor{ .scope = scope };
        if (!retained) try stage.outfit.wardrobe.apply(a, &actor);
        return .{
            .pose = stage.player.surface(scope) orelse -1,
            .layers = .{
                .scope = scope,
                .render_policy = stage.outfit.render_policy,
                .defaults = false,
                .binds = actor.binds,
                .unbinds = actor.unbinds,
                .frames = if (retained) &.{} else try stage.outfit.motion.frames(a, scope),
            },
            .view = .{
                .epoch = epoch,
                .retained = retained,
                .shell = if (retained) "" else try a.dupe(u8, stage.info.shell.path),
                .revision = stage.shell_revision,
                .render_policy = stage.outfit.render_policy,
            },
            .memory = memory,
        };
    }

    // Initial areas must be available to a leave in the very same script,
    // without waiting for a frame or retaining the render scratch arena.
    fn initial(self: *const Selection, stage: *Stage, args: []const t.Bytes) !?sm.Clip {
        if ((!self.view.retained and self.pose < 0) or (args.len != 1 and args.len != 4)) return null;
        var box: ?sm.Clip = null;
        if (args.len == 4) {
            var coords: [4]i32 = undefined;
            for (&coords, args) |*v, s| v.* = std.fmt.parseInt(i32, s, 10) catch return null;
            box = normalize(.{ .x = coords[0], .y = coords[1] }, .{ .x = coords[2], .y = coords[3] }) orelse return null;
        } else if (args[0].len == 0) return null;
        return stage.bridge.selection_source.initial(stage.bridge.io, stage.bridge.gpa, .{
            .actors = &.{},
            .shell = self.view.shell,
            // Only pinned selections use the displayed geometry. A scope
            // first created behind a lock will show this frozen pose instead.
            .shell_locked = self.view.retained,
            .shell_revision = self.view.revision,
            .render_policy = self.view.render_policy,
            .balloon = "",
            .alpha = stage.g.alpha,
            .paint_black = stage.g.paint_black,
            .no_move = stage.g.no_move,
        }, @intCast(@max(0, self.pose)), self.layers, if (box) |b| .{ .box = b } else .{ .name = args[0] });
    }

    fn publish(self: *const Selection, a: Allocator, actor: *t.Actor) !void {
        actor.surface = self.pose;
        actor.binds = try a.dupe(u32, self.layers.binds);
        actor.unbinds = try a.dupe(u32, self.layers.unbinds);
        actor.frames = try a.dupe(sm.Frame, self.layers.frames);
        actor.selection = self.view;
        actor.selection.?.shell = try a.dupe(u8, self.view.shell);
    }
};

pub const Modes = struct {
    collision_mode: t.CollisionMode = .off,
    active: std.array_hash_map.Auto(u32, Selection) = .empty,
    epoch: u64 = 0,

    pub fn deinit(self: *Modes, gpa: Allocator) void {
        for (self.active.values()) |*selection| selection.memory.deinit();
        self.active.deinit(gpa);
    }

    pub fn publish(self: *const Modes, a: Allocator, actor: *t.Actor) !bool {
        const selection = self.active.getPtr(actor.scope) orelse return false;
        try selection.publish(a, actor);
        return true;
    }

    pub fn change(self: *Modes, a: Allocator, stage: *Stage, c: t.Control) !?t.Event {
        if (c.kind == .collision_mode) {
            self.collision_mode = if (c.number == 0) .off else if (c.value.len == 0) .names else .outline;
            return null;
        }
        if (c.number == 0) {
            const selection = self.active.getPtr(c.scope) orelse return null;
            const result = selection.view.rect;
            selection.memory.deinit();
            _ = self.active.swapRemove(c.scope);
            const b = result orelse return try event(a, c.scope, "OnSelectModeCancel", null);
            return try event(a, c.scope, "OnSelectModeComplete", try std.fmt.allocPrint(a, "{d},{d},{d},{d}", .{ b.left, b.top, b.right, b.bottom }));
        }
        const args = if (c.args.len > 3) c.args[3..] else &.{};
        self.epoch +%= 1;
        if (self.active.getPtr(c.scope)) |selection| {
            selection.view.rect = try selection.initial(stage, args);
            selection.view.epoch = self.epoch;
            selection.drag = null;
        } else {
            var selection = try Selection.init(stage, c.scope, self.epoch);
            errdefer selection.memory.deinit();
            selection.view.rect = try selection.initial(stage, args);
            try self.active.put(stage.bridge.gpa, c.scope, selection);
        }
        return try event(a, c.scope, "OnSelectModeBegin", null);
    }

    pub fn lostCapture(self: *Modes, window: t.WindowId) bool {
        if (window.part != .shell) return false;
        const selection = self.active.getPtr(window.scope) orelse return false;
        const drag = selection.drag orelse return false;
        selection.view.rect = drag.previous;
        selection.drag = null;
        return true;
    }

    pub fn pointer(self: *Modes, a: Allocator, input: t.Input, hit: t.Hit, dirty: *bool) !?t.Event {
        const point = hit.selection orelse return null;
        const selection = self.active.getPtr(hit.scope) orelse return null;
        if (point.epoch != selection.view.epoch) return null;
        switch (input.kind) {
            .down, .double_click => if (input.button == 0) {
                selection.drag = .{ .anchor = point.endpoint, .previous = selection.view.rect };
                selection.view.rect = null;
                dirty.* = true;
            },
            .up, .move => {
                if (input.kind == .move or input.button == 0) {
                    const drag = selection.drag orelse return null;
                    const next = normalize(drag.anchor, point.endpoint);
                    if (!std.meta.eql(next, selection.view.rect)) {
                        selection.view.rect = next;
                        dirty.* = true;
                    }
                    if (input.kind == .move) return null;
                    selection.drag = null;
                }
            },
            else => return null,
        }
        const id = if (input.kind == .up) "OnSelectModeMouseUp" else "OnSelectModeMouseDown";
        return try event(a, hit.scope, id, try std.fmt.allocPrint(a, "{d},{d}", .{ hit.point.x, hit.point.y }));
    }
};
