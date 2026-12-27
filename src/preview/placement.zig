//! Native windows have independent positions, but each pair shares one logical
//! character anchor. Never infer that anchor from a temporary speech rectangle.
const std = @import("std");
const t = @import("../live_types.zig");
const relay = @import("../relay.zig");
const move = @import("../window_move.zig");
const common = @import("common.zig");
const Point = t.Point;

fn add(a: Point, b: Point) Point {
    return .{ .x = a.x +| b.x, .y = a.y +| b.y };
}

fn sub(a: Point, b: Point) Point {
    return .{ .x = a.x -| b.x, .y = a.y -| b.y };
}

fn rectangle(point: Point, size: common.Size) t.Area {
    return .{ .x = point.x, .y = point.y, .w = @intCast(size.w), .h = @intCast(size.h) };
}

fn bounds(frame: t.Frame) ?t.Area {
    return rectangle(frame.position, .from(frame.bitmap orelse return null));
}

fn fit(area: t.Area, size: common.Size, point: Point) Point {
    const work = common.Rect{ .x = area.x, .y = area.y, .w = area.w, .h = area.h };
    const pos = work.fit(.{ .x = point.x, .y = point.y }, size);
    return .{ .x = pos.x, .y = pos.y };
}

const Candidate = struct {
    natural: Point,
    position: Point,
    clipping: u64,
};

const Tween = struct {
    request: move.Request,
    start: u64,
    from: Point,
    to: Point,
};

const Pair = struct {
    scope: u32,
    area: t.Area,
    anchor: ?Point = null,
    drag: Point = .{},
    natural: Point = .{},
    right: ?bool = null,
    last_bounds: ?t.Area = null,
    motion: ?Tween = null,
    last_serial: u64 = 0,

    // A user can park the Balloon on another monitor. Fit it at the
    // requested destination, without changing the Shell's work area.
    fn candidate(self: *const Pair, layout: *const Layout, size: common.Size, natural: Point) Candidate {
        const desired = add(natural, self.drag);
        var pos = if (layout.can_position) fit(self.area, size, desired) else desired;
        if (!std.meta.eql(pos, desired) and (self.drag.x != 0 or self.drag.y != 0)) {
            if (layout.monitors) |lookup| {
                if (lookup.at(lookup.context, rectangle(desired, size))) |area| pos = fit(area, size, desired);
            }
        }
        const delta = sub(pos, desired);
        return .{ .natural = natural, .position = pos, .clipping = @as(u64, @abs(delta.x)) + @abs(delta.y) };
    }

    fn place(self: *Pair, layout: *const Layout, shell: *t.Frame, balloon: *t.Frame, choose_side: bool) void {
        const anchor = self.anchor orelse return;
        shell.position = add(anchor, shell.origin);
        if (layout.monitors) |lookup| {
            if (bounds(shell.*)) |rect| {
                if (self.last_bounds == null or !std.meta.eql(self.last_bounds.?, rect)) {
                    if (lookup.at(lookup.context, rect)) |area| self.area = area;
                    self.last_bounds = rect;
                }
            }
        }
        const size = common.Size.from(balloon.bitmap orelse return);
        var selected = self.candidate(layout, size, add(anchor, balloon.origin));
        if (layout.can_position and balloon.alternate != null) {
            // Compare both actual backgrounds, including their sidecar offsets.
            // Predicting the other side from the current bitmap can cause
            // asymmetric pairs to switch sides on every glyph.
            const alt_size: common.Size = if (balloon.alternate_size) |s| .{ .w = @intCast(s.x), .h = @intCast(s.y) } else size;
            const other = self.candidate(layout, alt_size, add(anchor, balloon.alternate.?));
            if (choose_side or self.right == null) {
                const width = if (shell.bitmap) |image| image.width else 0;
                const left_half = 2 * @as(i64, shell.position.x) + width < 2 * @as(i64, self.area.x) + self.area.w;
                self.right = if (selected.clipping == other.clipping) left_half else if (selected.clipping < other.clipping) balloon.right else !balloon.right;
            }
            if (self.right.? != balloon.right) selected = other;
        } else self.right = null;
        self.natural = selected.natural;
        balloon.position = selected.position;
    }

    fn initial(self: *Pair, shell: t.Frame, index: usize, count: usize) void {
        // Start the primary on the right, with room for its partner. A new
        // scope or an opened Balloon must never move an existing character.
        const area = self.area;
        const part: i64 = @intCast((count - index) * 2 - 1);
        const center = Point{
            .x = area.x + @as(i32, @intCast(@divTrunc(part * area.w, @as(i64, @intCast(count * 2))))),
            .y = area.y + @divTrunc(area.h, 2),
        };
        const bitmap = shell.bitmap orelse {
            self.anchor = center;
            return;
        };
        const corner = sub(center, .{ .x = @intCast(bitmap.width / 2), .y = @intCast(bitmap.height / 2) });
        self.anchor = sub(fit(area, .from(bitmap), corner), shell.origin);
    }
};

/// Mirrors the sorted Shell/Balloon pairs in View.frames. State is indexed
/// by scope identity, never by the size of a (possibly sparse) scope number.
pub const Layout = struct {
    bridge: *relay.Bridge,
    area: t.Area = .{},
    primary: t.Area = .{},
    can_position: bool = true,
    monitors: ?t.Monitors = null,
    completed: [t.max_scopes]move.Result = undefined,
    completed_count: usize = 0,
    pairs: [t.max_scopes]Pair = undefined,
    count: usize = 0,

    fn indexOf(self: *const Layout, scope: u32) ?usize {
        for (self.pairs[0..self.count], 0..) |*pair, i| if (pair.scope == scope) return i;
        return null;
    }

    pub fn side(self: *const Layout, scope: u32) ?bool {
        return self.pairs[self.indexOf(scope) orelse return null].right;
    }

    pub fn changedSide(self: *const Layout, frames: []const t.Frame) bool {
        for (self.pairs[0..self.count], 0..) |*pair, i| {
            const speech = &frames[2 * i + 1];
            if (speech.bitmap != null and pair.right != null and pair.right.? != speech.right) return true;
        }
        return false;
    }

    /// Re-evaluate geometry for the selected artwork, without starting a
    /// second movement or choosing the other side recursively.
    pub fn reflow(self: *Layout, frames: []t.Frame) void {
        for (self.pairs[0..self.count], 0..) |*pair, i| {
            pair.place(self, &frames[2 * i], &frames[2 * i + 1], false);
        }
    }

    pub fn didPresent(self: *Layout) void {
        if (self.completed_count == 0) return;
        self.bridge.reportMovements(self.completed[0..self.completed_count]);
        self.completed_count = 0;
    }

    fn complete(self: *Layout, result: move.Result) void {
        self.completed[self.completed_count] = result;
        self.completed_count += 1;
    }

    pub fn configure(self: *Layout, input: t.Input) bool {
        const area = if (input.area.w > 0 and input.area.h > 0) input.area else t.Area{ .w = input.screen.x, .h = input.screen.y };
        self.monitors = input.monitors;
        const primary = if (input.primary.w > 0 and input.primary.h > 0) input.primary else area;
        if (std.meta.eql(area, self.area) and std.meta.eql(primary, self.primary) and self.can_position == input.can_position) return false;
        for (self.pairs[0..self.count]) |*pair| pair.last_bounds = null;
        self.primary = primary;
        self.area = area;
        self.can_position = input.can_position;
        return true;
    }

    fn match(self: *Layout, frames: []const t.Frame) void {
        const count = frames.len / 2;
        if (self.count == count) {
            for (self.pairs[0..count], 0..) |*pair, i| {
                if (pair.scope != frames[i * 2].id.scope) break;
            } else return;
        }
        var next: [t.max_scopes]Pair = undefined;
        for (next[0..count], 0..) |*pair, i| {
            const scope = frames[2 * i].id.scope;
            pair.* = if (self.indexOf(scope)) |old| self.pairs[old] else .{ .scope = scope, .area = self.area };
        }
        @memcpy(self.pairs[0..count], next[0..count]);
        self.count = count;
    }

    pub fn sync(self: *Layout, frames: []t.Frame, requests: []const move.Request, reset: bool, reset_balloons: bool, now: u64) void {
        self.match(frames);
        for (self.pairs[0..self.count], 0..) |*pair, i| {
            const shell = &frames[2 * i];
            const balloon = &frames[2 * i + 1];
            if (reset) {
                pair.area = self.primary;
                pair.anchor = null;
            }
            if (reset_balloons) pair.drag = .{};
            if (pair.anchor == null and (shell.bitmap != null or balloon.bitmap != null))
                pair.initial(shell.*, i, self.count);
            pair.place(self, shell, balloon, true);
            if (pair.motion) |motion| {
                for (requests) |*req| {
                    if (req.serial == motion.request.serial) break;
                } else pair.motion = null;
            }
        }
        // Resolve peers against the same pre-move layout, regardless of order.
        for (requests) |req| {
            const i = self.indexOf(req.scope) orelse continue;
            const pair = &self.pairs[i];
            if (req.serial == pair.last_serial) {
                if (req.cancel and pair.motion != null) self.report(pair, frames[2 * i].position, now, true);
                continue;
            }
            pair.last_serial = req.serial;
            const shell = frames[2 * i];
            const own = if (self.can_position) bounds(shell) else null;
            const peer = if (req.peerScope()) |id| if (self.indexOf(id)) |j| bounds(frames[2 * j]) else null else null;
            const target = if (own) |rect| req.target(rect, pair.area, self.primary, peer) else null;
            if (target) |to| {
                pair.motion = .{ .request = req, .start = now, .from = shell.position, .to = to };
                if (req.cancel) self.report(pair, shell.position, now, true);
            } else {
                pair.motion = null;
                self.complete(.{
                    .scope = req.scope,
                    .serial = req.serial,
                    .canceled = true,
                    .position = if (own != null) shell.position else null,
                });
            }
        }
        _ = self.advance(frames, now);
    }

    fn report(self: *Layout, pair: *Pair, position: ?Point, now: u64, canceled: bool) void {
        const motion = pair.motion.?;
        const elapsed = now -| motion.start;
        if (!canceled and elapsed < motion.request.duration and !std.meta.eql(motion.from, motion.to)) return;
        self.complete(.{
            .scope = pair.scope,
            .serial = motion.request.serial,
            .position = position,
            .remaining = if (position) |pos| sub(motion.to, pos) else .{},
            .elapsed = elapsed,
            .canceled = canceled,
        });
        pair.motion = null;
    }

    pub fn advance(self: *Layout, frames: []t.Frame, now: u64) bool {
        var changed = false;
        for (self.pairs[0..self.count], 0..) |*pair, i| {
            const motion = pair.motion orelse continue;
            const shell = &frames[2 * i];
            if (!self.can_position or shell.bitmap == null) {
                self.report(pair, null, now, true);
                continue;
            }
            const pos = motion.request.interpolate(motion.from, motion.to, now -| motion.start);
            if (!std.meta.eql(pos, shell.position)) {
                pair.anchor = sub(pos, shell.origin);
                pair.place(self, shell, &frames[2 * i + 1], true);
                changed = true;
            }
            self.report(pair, shell.position, now, false);
        }
        return changed;
    }

    pub fn interrupt(self: *Layout, frames: []const t.Frame, id: t.WindowId, now: u64) void {
        if (id.part != .shell) return;
        const i = self.indexOf(id.scope) orelse return;
        const pair = &self.pairs[i];
        if (pair.motion != null) self.report(pair, frames[2 * i].position, now, true);
    }

    pub fn reposition(self: *Layout, frames: []t.Frame, id: t.WindowId, pos: Point, area: t.Area, now: u64) bool {
        const i = self.indexOf(id.scope) orelse return false;
        const pair = &self.pairs[i];
        const shell = &frames[2 * i];
        const balloon = &frames[2 * i + 1];
        const dest = if (area.w > 0 and area.h > 0) area else pair.area;
        switch (id.part) {
            .shell => {
                if (!self.can_position or shell.bitmap == null) return false;
                self.interrupt(frames, id, now);
                pair.area = dest;
                pair.anchor = sub(fit(dest, .from(shell.bitmap.?), pos), shell.origin);
            },
            .balloon => {
                if (balloon.locked or balloon.bitmap == null) return false;
                const point = if (self.can_position) fit(dest, .from(balloon.bitmap.?), pos) else pos;
                pair.drag = sub(point, pair.natural);
                balloon.position = point;
                return true;
            },
        }
        pair.place(self, shell, balloon, true);
        return true;
    }
};

fn testBridge() relay.Bridge {
    return .{ .io = testing.io, .gpa = testing.allocator, .config = undefined, .jobs = .initBuffer(&.{}) };
}

const testing = std.testing;

fn testWindows(a: std.mem.Allocator) ![4]t.Frame {
    const bitmap = try @import("../surface/model.zig").Bitmap.init(a, 20, 32);
    return .{
        .{ .id = .{}, .bitmap = bitmap, .origin = .{ .x = -3, .y = -5 } },
        .{ .id = .{ .part = .balloon }, .bitmap = bitmap, .origin = .{ .x = -20 } },
        .{ .id = .{ .scope = 12 }, .bitmap = bitmap },
        .{ .id = .{ .scope = 12, .part = .balloon }, .bitmap = bitmap, .origin = .{ .x = 20 } },
    };
}

const test_area = t.Area{ .x = -800, .y = -100, .w = 800, .h = 600 };

test "an independently dragged Balloon follows only its own Shell across redraws and hide/show" {
    var frames = try testWindows(testing.allocator);
    const bitmap = frames[0].bitmap.?;
    defer testing.allocator.free(bitmap.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .area = test_area, .primary = test_area, .bridge = &bridge };
    layout.sync(&frames, &.{}, false, false, 0);
    const body = frames[0].position;
    const bubble = frames[1].position;
    const companion = frames[2].position;
    const other = frames[3].position;
    const delta = Point{ .x = 26, .y = -32 };
    const step = Point{ .x = -45, .y = 17 };
    try testing.expect(layout.reposition(&frames, frames[1].id, add(bubble, delta), test_area, 1));
    try testing.expectEqual(body, frames[0].position);
    try testing.expectEqual(add(bubble, delta), frames[1].position);
    try testing.expect(layout.reposition(&frames, frames[0].id, add(body, step), test_area, 2));
    try testing.expectEqual(add(add(bubble, delta), step), frames[1].position);
    frames[1].bitmap = null;
    layout.sync(&frames, &.{}, false, false, 3);
    frames[1].bitmap = bitmap;
    frames[1].origin.y += 9;
    frames[0].origin.x -= 4;
    layout.sync(&frames, &.{}, false, false, 4);
    try testing.expectEqual(body.x + step.x - 4, frames[0].position.x);
    try testing.expectEqual(bubble.y + delta.y + step.y + 9, frames[1].position.y);
    try testing.expectEqual(companion, frames[2].position);
    try testing.expectEqual(other, frames[3].position);
    layout.sync(&frames, &.{}, false, true, 5);
    try testing.expectEqual(bubble.y + step.y + 9, frames[1].position.y);
    try testing.expectEqual(body.x + step.x - 4, frames[0].position.x);
}

test "an automatic Balloon can change sides at the edge without displacing the Shell" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .area = test_area, .primary = test_area, .bridge = &bridge };
    frames[1].alternate = .{ .x = 17 };
    layout.sync(&frames, &.{}, false, false, 0);
    const orig = frames[0].position;
    const edge = Point{ .x = test_area.x, .y = 60 };
    try testing.expect(layout.reposition(&frames, frames[0].id, edge, test_area, 0));
    try testing.expectEqual(edge, frames[0].position);
    try testing.expectEqual(edge.x + 20, frames[1].position.x);
    frames[1].locked = true;
    try testing.expect(!layout.reposition(&frames, frames[1].id, orig, test_area, 0));
    try testing.expectEqual(edge.x + 20, frames[1].position.x);
    layout.sync(&frames, &.{}, true, false, 1);
    try testing.expectEqual(orig, frames[0].position);
    try testing.expectEqual(orig.x - 17, frames[1].position.x);
}

test "a timed move survives fresh frames, carries an adjusted balloon, and acknowledges only once" {
    var buffer: [1]relay.Job = undefined;
    var bridge = relay.Bridge{ .io = testing.io, .gpa = testing.allocator, .config = undefined, .jobs = .initBuffer(&buffer) };
    defer bridge.deinit();
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var layout = Layout{ .area = test_area, .bridge = &bridge };
    layout.sync(&frames, &.{}, false, false, 0);
    const shell = frames[0].position;
    const balloon = frames[1].position;
    const motions = [_]move.Request{.{ .serial = 1, .scope = 0, .duration = 200, .x = 96, .base = .me }};
    layout.sync(&frames, &motions, false, false, 100);
    try testing.expect(layout.advance(&frames, 200));
    try testing.expectEqual(shell.x + 48, frames[0].position.x);
    try testing.expectEqual(balloon.x + 48, frames[1].position.x);
    const shift = Point{ .x = -10, .y = 24 };
    try testing.expect(layout.reposition(&frames, frames[1].id, add(frames[1].position, shift), test_area, 200));
    layout.sync(&frames, &motions, false, false, 230);
    try testing.expect(layout.advance(&frames, 300));
    try testing.expectEqual(shell.x + 96, frames[0].position.x);
    try testing.expectEqual(balloon.x + 96 + shift.x, frames[1].position.x);
    try testing.expect(bridge.next() == null);
    layout.didPresent();
    const end = (bridge.next() orelse return error.MissingCompletion).movement;
    try testing.expect(!end.canceled);
    try testing.expectEqual(frames[0].position, end.position.?);
    layout.sync(&frames, &motions, false, false, 400);
    try testing.expect(!layout.advance(&frames, 600));
    try testing.expect(bridge.next() == null);
}

test "automatic side selection keeps user adjustments separate from temporary clipping" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .area = test_area, .primary = test_area, .bridge = &bridge };
    frames[1].alternate = .{ .x = 17 };
    layout.sync(&frames, &.{}, false, false, 0);
    const left = Point{ .x = test_area.x + 100, .y = 50 };
    try testing.expect(layout.reposition(&frames, frames[0].id, left, test_area, 0));
    try testing.expectEqual(true, layout.side(0).?);
    try testing.expectEqual(left.x + 20, frames[1].position.x);
    const adjusted = add(frames[1].position, .{ .x = 5, .y = 7 });
    try testing.expect(layout.reposition(&frames, frames[1].id, adjusted, test_area, 0));
    // A new script explicitly chooses the side the desktop had already selected.
    frames[1].origin = frames[1].alternate.?;
    frames[1].right = true;
    frames[1].alternate = null;
    layout.sync(&frames, &.{}, false, false, 1);
    try testing.expectEqual(adjusted, frames[1].position);
    frames[1].alternate = .{ .x = -23 };
    const right = Point{ .x = -20, .y = 50 };
    try testing.expect(layout.reposition(&frames, frames[0].id, right, test_area, 2));
    try testing.expectEqual(false, layout.side(0).?);
    try testing.expectEqual(right.x - 20 + 5, frames[1].position.x);
    try testing.expectEqual(adjusted.y, frames[1].position.y);
}

test "automatic facing compares each image's own width rather than oscillating between glyphs" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    const Bitmap = @import("../surface/model.zig").Bitmap;
    const left = try Bitmap.init(testing.allocator, 350, 20);
    defer testing.allocator.free(left.pixels);
    const right = try Bitmap.init(testing.allocator, 430, 20);
    defer testing.allocator.free(right.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    const work = t.Area{ .w = 800, .h = 600 };
    var layout = Layout{ .area = work, .bridge = &bridge };
    frames[1].bitmap = left;
    frames[1].origin.x = -353;
    frames[1].alternate = .{ .x = 17 };
    frames[1].alternate_size = .{ .x = 430, .y = 20 };
    layout.sync(&frames, &.{}, false, false, 0);
    // On the left half the right-facing image is normally preferred. Here
    // only the left image fits; comparing with a width of 350 on both sides
    // would select the wrong image and then switch back after rendering it.
    try testing.expect(layout.reposition(&frames, frames[0].id, .{ .x = 369, .y = 80 }, work, 1));
    try testing.expectEqual(false, layout.side(0).?);
    try testing.expectEqual(19, frames[1].position.x);
    frames[1].bitmap = right;
    frames[1].origin.x = 17;
    frames[1].alternate = .{ .x = -353 };
    frames[1].alternate_size = .{ .x = 350, .y = 20 };
    frames[1].right = true;
    layout.sync(&frames, &.{}, false, false, 2);
    try testing.expectEqual(false, layout.side(0).?);
    try testing.expectEqual(19, frames[1].position.x);
}

test "dragging a clipped Balloon back into view makes it follow even while its default remains clipped" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .area = test_area, .bridge = &bridge };
    layout.sync(&frames, &.{}, false, false, 0);
    const edge = Point{ .x = test_area.x, .y = 100 };
    try testing.expect(layout.reposition(&frames, frames[0].id, edge, test_area, 1));
    try testing.expectEqual(edge.x, frames[1].position.x);
    const visible = Point{ .x = edge.x + 70, .y = 120 };
    try testing.expect(layout.reposition(&frames, frames[1].id, visible, test_area, 2));
    const step = Point{ .x = 9, .y = 6 };
    try testing.expect(layout.reposition(&frames, frames[0].id, add(edge, step), test_area, 3));
    try testing.expectEqual(add(visible, step), frames[1].position);
}

test "moving one scope across monitors does not move its partner or change its script coordinate base" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .bridge = &bridge };
    var second = test_area;
    second.x = 0;
    const Displays = struct {
        fn resolve(ctx: *anyopaque, area: t.Area) ?t.Area {
            const monitor: *const t.Area = @ptrCast(@alignCast(ctx));
            return if (area.x < 0) test_area else monitor.*;
        }
    };
    var tick = t.Input{ .kind = .tick, .area = test_area, .primary = test_area, .monitors = .{ .context = &second, .at = Displays.resolve } };
    _ = layout.configure(tick);
    layout.sync(&frames, &.{}, false, false, 0);
    const other = frames[3].position;
    const across = Point{ .x = 125, .y = 70 };
    try testing.expect(layout.reposition(&frames, frames[1].id, across, second, 1));
    layout.sync(&frames, &.{}, false, false, 1);
    try testing.expectEqual(across, frames[1].position);
    const step = Point{ .x = -27, .y = 18 };
    try testing.expect(layout.reposition(&frames, frames[0].id, add(frames[0].position, step), test_area, 1));
    try testing.expectEqual(add(across, step), frames[1].position);
    layout.sync(&frames, &.{}, false, true, 1);
    try testing.expect(layout.reposition(&frames, frames[0].id, .{ .x = 320, .y = 10 }, second, 1));
    tick.area = second;
    _ = layout.configure(tick);
    layout.sync(&frames, &.{}, false, false, 2);
    try testing.expectEqual(other, frames[3].position);
    layout.sync(&frames, &.{.{ .scope = 12, .serial = 1, .x = 37 }}, false, false, 3);
    try testing.expectEqual(test_area.x + 37, frames[2].position.x);
    layout.didPresent();
    _ = bridge.next();
    layout.sync(&frames, &.{.{ .scope = 12, .serial = 2, .base = .global, .x = 400 }}, false, false, 4);
    try testing.expectEqual(420, frames[3].position.x);
}

test "cancellation acknowledges the last applied position even before the first tick or after a drag" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .area = test_area, .bridge = &bridge };
    var request = move.Request{ .scope = 0, .serial = 1, .duration = 200, .base = .me, .x = 100, .cancel = true };
    layout.sync(&frames, &.{request}, false, false, 0);
    const start = frames[0].position;
    layout.didPresent();
    const early = (bridge.next() orelse return error.MissingCompletion).movement;
    try testing.expect(early.canceled);
    try testing.expectEqual(start, early.position.?);
    try testing.expectEqual(100, early.remaining.x);
    request.serial = 2;
    request.cancel = false;
    layout.sync(&frames, &.{request}, false, false, 100);
    try testing.expect(layout.advance(&frames, 150));
    layout.interrupt(&frames, frames[0].id, 150);
    layout.didPresent();
    request.cancel = true;
    layout.sync(&frames, &.{request}, false, false, 200);
    layout.didPresent();
    const interrupted = (bridge.next() orelse return error.MissingCompletion).movement;
    try testing.expect(interrupted.canceled);
    try testing.expectEqual(start.x + 25, interrupted.position.?.x);
    try testing.expectEqual(75, interrupted.remaining.x);
    try testing.expect(!layout.advance(&frames, 400));
    try testing.expect(bridge.next() == null);
}
