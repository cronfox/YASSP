//! Native windows have independent positions, but each pair shares one logical
//! character anchor. Never infer that anchor from a temporary speech rectangle.
const std = @import("std");
const t = @import("../live_types.zig");
const relay = @import("../relay.zig");
const move = @import("../desktop/window_move.zig");
const common = @import("common.zig");
const Point = t.Point;
const Position = @import("../settings/personal.zig").Position;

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

fn reference(frame: t.Frame) ?move.Reference {
    return .{ .area = bounds(frame) orelse return null, .base = frame.surface_base };
}

fn fit(area: t.Area, size: common.Size, point: Point) Point {
    // Fit in work-area coordinates so an oversized bitmap cannot overflow
    // while forming the far edge of a monitor at a signed desktop limit.
    const work = common.Rect{ .x = 0, .y = 0, .w = area.w, .h = area.h };
    const pos = work.fit(.{ .x = point.x -| area.x, .y = point.y -| area.y }, size);
    return .{ .x = area.x +| pos.x, .y = area.y +| pos.y };
}

// During a side change, placement can precede repainting the opposite bitmap.
const BalloonSide = struct {
    origin: Point,
    size: common.Size,
    limit: bool,

    fn from(frame: *const t.Frame, alternate: bool) BalloonSide {
        const size = common.Size.from(frame.bitmap.?);
        if (!alternate) return .{ .origin = frame.origin, .size = size, .limit = frame.balloon_limit };
        return .{
            .origin = frame.alternate.?,
            .size = if (frame.alternate_size) |s|
                .{ .w = @intCast(s.x), .h = @intCast(s.y) }
            else if (frame.balloon_body) |body|
                .{ .w = @intCast(body.w), .h = @intCast(body.h) }
            else
                size,
            .limit = frame.alternate_limit orelse frame.balloon_limit,
        };
    }
};

const Destination = struct { rect: t.Area, work: t.Area };

const Candidate = struct {
    natural: Point,
    position: Point,
    clipping: u64 = 0,
    destination: ?Destination = null,
};

const Tween = struct {
    request: move.Request,
    start: u64,
    from: Point,
    to: Point,
    previous: Point,

    // A fixed axis follows layout, not the rectangle measured at submission.
    fn commanded(self: *const Tween, sample: Point, fallback: Point) Point {
        const horizontal = self.request.x != null or self.request.base == .apart or self.request.base == .touch;
        return .{
            .x = if (horizontal) sample.x else fallback.x,
            .y = if (self.request.y != null) sample.y else fallback.y,
        };
    }
};

// In native window coordinates, independent of the Shell's artwork scale.
const magnet = 16;

fn edgeY(area: t.Area, height: i32, alignment: t.DesktopAlignment) i32 {
    // The lower edge of an oversized bitmap still belongs above the panel.
    return if (alignment == .top) area.y else area.y +| (area.h - height);
}

fn edgeX(area: t.Area, width: i32, alignment: t.DesktopAlignment) i32 {
    return if (alignment == .left) area.x else area.x +| (area.w - width);
}

fn sideDock(alignment: t.DesktopAlignment) bool {
    return alignment == .left or alignment == .right;
}

const Pair = struct {
    scope: u32,
    area: t.Area,
    anchor: ?Point = null,
    saved_anchor: ?Point = null,
    dragged_anchor: ?Point = null,
    drag: Point = .{},
    natural: Point = .{},
    balloon_destination: ?Destination = null,
    right: ?bool = null,
    last_bounds: ?t.Area = null,
    // null until a real Shell has been placed. A Balloon can appear first.
    alignment: ?t.DesktopAlignment = null,
    docked: bool = false,
    absolute: bool = false,
    motion: ?Tween = null,
    last_serial: u64 = 0,

    fn candidate(self: *const Pair, layout: *const Layout, side: BalloonSide, drag: Point, editor: t.EditorPosition) Candidate {
        const natural = add(self.anchor.?, side.origin);
        const adjusted = add(natural, drag);
        // Resolve both axes before fitting: an editor can specify just one
        // screen coordinate and thereby choose a different monitor.
        const desired = Point{ .x = editor.left orelse adjusted.x, .y = editor.top orelse adjusted.y };
        var result = Candidate{ .natural = natural, .position = desired };
        if (!layout.can_position or !side.limit) return result;

        result.position = fit(self.area, side.size, desired);
        if (std.meta.eql(result.position, desired)) return result;
        if (drag.x != 0 or drag.y != 0 or editor.left != null or editor.top != null) {
            if (layout.monitors) |lookup| {
                const rect = rectangle(desired, side.size);
                const work = lookup.at(lookup.context, rect) orelse self.area;
                result.destination = .{ .rect = rect, .work = work };
                if (!std.meta.eql(work, self.area)) result.position = fit(work, side.size, desired);
            }
        }
        result.clipping = @abs(@as(i64, result.position.x) - desired.x) + @abs(@as(i64, result.position.y) - desired.y);
        return result;
    }

    fn park(self: *Pair, shell: *const t.Frame, alignment: t.DesktopAlignment, point: Point, cause: enum { initial, restore, drag, resize }) void {
        const size = common.Size.from(shell.bitmap.?);
        // Only fit X for user placement or a changed work area. A temporary
        // pose may grow past a side without changing the logical X anchor.
        var pos = if (cause == .resize and self.last_bounds != null) point else fit(self.area, size, point);
        if (cause != .resize or self.alignment != alignment) self.absolute = false;
        const edge = edgeY(self.area, @intCast(size.h), alignment);
        self.docked = switch (alignment) {
            .free => false,
            .top, .bottom, .left, .right => true,
            .auto => switch (cause) {
                .initial => true,
                // A saved gap, however small, is not a new drag gesture.
                .restore => pos.y == edge,
                .drag => @abs(@as(i64, pos.y) - edge) <= magnet,
                .resize => self.docked,
            },
        };
        if (sideDock(alignment)) {
            pos.x = edgeX(self.area, @intCast(size.w), alignment);
        } else if (self.docked) pos.y = edge;
        self.alignment = alignment;
        self.anchor = sub(pos, shell.origin);
        self.last_bounds = rectangle(pos, size);
    }

    fn place(self: *Pair, layout: *const Layout, shell: *t.Frame, balloon: *t.Frame, choose_side: bool) void {
        shell.position = add(self.anchor orelse return, shell.origin);
        if (bounds(shell.*)) |rect| {
            const alignment = if (layout.can_position) shell.desktop_alignment else .free;
            if (self.alignment != alignment or self.last_bounds == null or !std.meta.eql(self.last_bounds.?, rect)) {
                if (self.alignment != alignment or self.docked) {
                    self.park(shell, alignment, shell.position, .resize);
                    shell.position = add(self.anchor.?, shell.origin);
                } else {
                    // A free or scripted anchor must survive a repaint, even
                    // when a changed surface extends outside the work area.
                    if (layout.monitors) |lookup| {
                        if (lookup.at(lookup.context, rect)) |area| self.area = area;
                    }
                    self.last_bounds = rect;
                }
            }
        }
        shell.reference = if (self.absolute) .output else if (self.docked and (self.alignment == .auto or self.alignment == .bottom)) .bottom else .top;
        balloon.reference = shell.reference;
        self.balloon_destination = null;
        if (balloon.bitmap == null) return;
        const drag = if (balloon.locked) Point{} else self.drag;
        const editor = if (layout.can_position) balloon.editor_position else t.EditorPosition{};
        if (editor.left != null or editor.top != null) balloon.reference = .output;
        if (!layout.can_position or balloon.alternate == null) self.right = null;
        const compare = layout.can_position and balloon.alternate != null and (choose_side or self.right == null);
        const opposite = !compare and self.right != null and self.right.? != balloon.right;
        var selected = self.candidate(layout, .from(balloon, opposite), drag, editor);
        if (compare) {
            // Compare each background's own dimensions, offsets and limit.
            // An unrestricted side incurs no correction for leaving the screen.
            const other = self.candidate(layout, .from(balloon, true), drag, editor);
            const width = if (shell.bitmap) |image| image.width else 0;
            const left_half = 2 * @as(i64, shell.position.x) + width < 2 * @as(i64, self.area.x) + self.area.w;
            // The opposite side is probed from its undecorated PNG. Use
            // the same bounds here or each animation frame can flip sides.
            const clipping = if (balloon.balloon_body) |body| self.candidate(layout, .{
                .origin = add(balloon.origin, .{ .x = body.x, .y = body.y }),
                .size = .{ .w = @intCast(body.w), .h = @intCast(body.h) },
                .limit = balloon.balloon_limit,
            }, drag, editor).clipping else selected.clipping;
            self.right = if (clipping == other.clipping) left_half else if (clipping < other.clipping) balloon.right else !balloon.right;
            if (self.right.? != balloon.right) selected = other;
        }
        self.natural = selected.natural;
        self.balloon_destination = selected.destination;
        balloon.position = selected.position;
    }

    fn restore(self: *Pair, layout: *const Layout, shell: *const t.Frame) void {
        // Balloon-only speech can precede the first real Shell. Only its
        // actual bitmap and signed origin tell us what must fit on screen.
        const anchor = self.saved_anchor orelse return;
        const bitmap = shell.bitmap orelse return;
        self.saved_anchor = null;
        if (shell.locked or !layout.can_position) return;
        const size = common.Size.from(bitmap);
        const pos = add(anchor, shell.origin);
        var area = layout.area;
        if (layout.monitors) |lookup| {
            area = lookup.at(lookup.context, rectangle(pos, size)) orelse area;
        }
        if (area.w <= 0 or area.h <= 0) return;
        self.area = area;
        self.park(shell, shell.desktop_alignment, pos, .restore);
    }

    fn initial(self: *Pair, shell: *const t.Frame, layout: *const Layout, index: usize, count: usize) void {
        // Start the primary on the right, with room for its partner. A new
        // scope or an opened Balloon must never move an existing character.
        const area = self.area;
        const part: i64 = @intCast((count - index) * 2 - 1);
        const center = Point{
            .x = area.x +| @as(i32, @intCast(@divTrunc(part * area.w, @as(i64, @intCast(count * 2))))),
            .y = area.y +| @divTrunc(area.h, 2),
        };
        const bitmap = shell.bitmap orelse {
            self.anchor = center;
            return;
        };
        const corner = sub(center, .{ .x = @intCast(bitmap.width / 2), .y = @intCast(bitmap.height / 2) });
        const alignment = if (layout.can_position) shell.desktop_alignment else .free;
        const position = if (layout.can_position) shell.default_position.corner(bitmap, shell.surface_base, alignment, corner) else corner;
        if (!std.meta.eql(position, corner)) {
            if (layout.monitors) |lookup| {
                if (lookup.at(lookup.context, rectangle(position, .from(bitmap)))) |work| self.area = work;
            }
        }
        self.park(shell, alignment, position, .initial);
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
    sticky: @import("../desktop/window_groups.zig").Table = .{},
    count: usize = 0,
    // Indexed by the bounded preferences list, not the numeric scope.
    pending_anchors: [t.max_scopes]bool = @splat(true),
    pending_drags: [t.max_scopes]bool = @splat(true),
    dragging: ?struct { id: t.WindowId, from: Point, to: ?Point = null } = null,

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
        const primary = if (input.primary.w > 0 and input.primary.h > 0) input.primary else area;
        const changed = !std.meta.eql(area, self.area) or !std.meta.eql(primary, self.primary) or
            self.can_position != input.can_position or !std.meta.eql(self.monitors, input.monitors);
        self.monitors = input.monitors;
        var reflow_needed = changed;
        for (self.pairs[0..self.count]) |*pair| {
            // An editor or dragged Balloon can be on another output. A panel
            // change there must not replace the Shell's script coordinate base.
            if (!reflow_needed) {
                if (pair.balloon_destination) |dest| {
                    if (self.monitors) |lookup| {
                        const work = lookup.at(lookup.context, dest.rect) orelse pair.area;
                        reflow_needed = !std.meta.eql(work, dest.work);
                    }
                }
            }
            // The tick already supplies the active and primary work areas.
            if (!changed and (pair.last_bounds == null or self.monitors == null or
                std.meta.eql(pair.area, area) or std.meta.eql(pair.area, primary))) continue;
            var work = if (std.meta.eql(pair.area, self.primary)) primary else area;
            if (self.monitors) |lookup| {
                if (pair.last_bounds) |rect| work = lookup.at(lookup.context, rect) orelse area;
            }
            if (std.meta.eql(work, pair.area)) continue;
            pair.area = work;
            pair.last_bounds = null;
            reflow_needed = true;
        }
        self.primary = primary;
        self.area = area;
        self.can_position = input.can_position;
        return reflow_needed;
    }

    fn newPair(self: *Layout, scope: u32) Pair {
        var pair = Pair{ .scope = scope, .area = self.area };
        for (self.bridge.config.personal.positions, 0..) |saved, i| {
            if (saved.scope != scope) continue;
            if (self.can_position) {
                if (self.pending_anchors[i]) pair.saved_anchor = saved.anchor;
                if (self.pending_drags[i]) pair.drag = saved.drag orelse .{};
            }
            self.pending_anchors[i] = false;
            self.pending_drags[i] = false;
            break;
        }
        return pair;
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
            pair.* = if (self.indexOf(scope)) |old| self.pairs[old] else self.newPair(scope);
        }
        @memcpy(self.pairs[0..count], next[0..count]);
        self.count = count;
    }

    pub fn sync(self: *Layout, frames: []t.Frame, requests: []const move.Request, reset: bool, reset_balloons: bool, now: u64) void {
        // A reset applies even to scopes that have not appeared yet.
        if (reset) self.pending_anchors = @splat(false);
        if (reset_balloons) self.pending_drags = @splat(false);
        self.match(frames);
        if (self.dragging) |drag| {
            const i = self.indexOf(drag.id.scope);
            const speech = drag.id.part == .balloon;
            if (i == null or (if (speech) reset_balloons else reset)) {
                self.dragging = null;
            } else {
                const frame = &frames[2 * i.? + @as(usize, @intFromBool(speech))];
                if (!self.can_position or frame.locked or frame.bitmap == null) self.dragging = null;
            }
        }
        for (self.pairs[0..self.count], 0..) |*pair, i| {
            const shell = &frames[2 * i];
            const balloon = &frames[2 * i + 1];
            if (reset) {
                pair.area = if (self.primary.w > 0 and self.primary.h > 0) self.primary else self.area;
                pair.anchor = null;
                pair.saved_anchor = null;
                pair.alignment = null;
                pair.last_bounds = null;
                pair.docked = false;
                pair.absolute = false;
            } else pair.restore(self, shell);
            if (reset_balloons) pair.drag = .{};
            if ((pair.alignment == null and shell.bitmap != null) or (pair.anchor == null and balloon.bitmap != null))
                pair.initial(shell, self, i, self.count);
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
            const own = if (self.can_position) reference(shell) else null;
            const peer = if (req.peerScope()) |id| if (self.indexOf(id)) |j| reference(frames[2 * j]) else null else null;
            const target = if (own) |rect| req.target(rect, pair.area, self.primary, peer) else null;
            if (target) |to| {
                pair.motion = .{ .request = req, .start = now, .from = shell.position, .to = to, .previous = shell.position };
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
        // Two concurrent group walks must not feed their deltas back into
        // each other. The latest request drives the group; solo walks coexist.
        for (0..self.sticky.count) |g| {
            var driver: ?usize = null;
            for (self.sticky.group(g)) |scope| {
                const i = self.indexOf(scope) orelse continue;
                const motion = self.pairs[i].motion orelse continue;
                if (motion.request.ignore_sticky) continue;
                if (driver) |prev| {
                    const newer = motion.request.serial > self.pairs[prev].motion.?.request.serial;
                    const stop = if (newer) prev else i;
                    self.report(&self.pairs[stop], frames[2 * stop].position, now, true);
                    if (!newer) continue;
                }
                driver = i;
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
            .remaining = if (position) |pos| motion.commanded(sub(motion.to, pos), .{}) else .{},
            .elapsed = elapsed,
            .canceled = canceled,
        });
        pair.motion = null;
    }

    /// Only the actual displacement propagates. A follower is not another
    /// tween and emits no completion; parking applies its own locked axes.
    fn follow(self: *Layout, frames: []t.Frame, leader: u32, delta: Point, manual: bool) void {
        if (delta.x == 0 and delta.y == 0) return;
        for (self.sticky.members(leader)) |scope| {
            if (scope == leader) continue;
            const i = self.indexOf(scope) orelse continue;
            const pair = &self.pairs[i];
            const shell = &frames[2 * i];
            if (pair.motion != null or shell.locked or shell.bitmap == null) continue;
            const point = add(shell.position, delta);
            const rect = rectangle(point, .from(shell.bitmap.?));
            if (self.monitors) |lookup| {
                if (lookup.at(lookup.context, rect)) |area| pair.area = area;
            }
            // Apply the leader's snap only once. A second magnetic snap per
            // frame would absorb every small vertical tween step.
            if (shell.desktop_alignment == .auto and delta.y != 0)
                pair.docked = point.y == edgeY(pair.area, rect.h, .auto);
            if (manual) pair.absolute = false;
            pair.park(shell, shell.desktop_alignment, point, .resize);
            pair.place(self, shell, &frames[2 * i + 1], true);
            if (manual) pair.dragged_anchor = pair.anchor;
        }
    }

    pub fn advance(self: *Layout, frames: []t.Frame, now: u64) bool {
        var changed = false;
        for (self.pairs[0..self.count], 0..) |*pair, i| {
            const motion = if (pair.motion) |*active| active else continue;
            const shell = &frames[2 * i];
            if (!self.can_position or shell.bitmap == null) {
                self.report(pair, null, now, true);
                continue;
            }
            const sample = motion.request.interpolate(motion.from, motion.to, now -| motion.start);
            const pos = motion.commanded(sample, shell.position);
            const absolute = if (motion.request.y == null) pair.absolute else switch (motion.request.base) {
                .global => true,
                .me => pair.absolute,
                else => false,
            };
            if (absolute != pair.absolute or !std.meta.eql(pos, shell.position)) {
                pair.absolute = absolute;
                // Script motion along an edge keeps its dock. A move away
                // releases it until the next drag or alignment change.
                const rect = rectangle(pos, .from(shell.bitmap.?));
                if (self.monitors) |lookup| {
                    if (lookup.at(lookup.context, rect)) |area| pair.area = area;
                }
                if (pair.docked) {
                    const alignment = shell.desktop_alignment;
                    pair.docked = !absolute and if (sideDock(alignment))
                        pos.x == edgeX(pair.area, rect.w, alignment)
                    else
                        pos.y == edgeY(pair.area, rect.h, alignment);
                }
                pair.last_bounds = rect;
                pair.anchor = sub(pos, shell.origin);
                pair.place(self, shell, &frames[2 * i + 1], true);
                changed = true;
            }
            // A new origin or a redocked bitmap can change shell.position
            // without advancing time, or hide an entire step of the tween.
            if (!std.meta.eql(sample, motion.previous)) {
                if (!motion.request.ignore_sticky) self.follow(frames, pair.scope, sub(sample, motion.previous), false);
                motion.previous = sample;
                changed = true;
            }
        }
        // Keep every solo driver marked until all group displacements for
        // this frame have been applied, independent of numeric scope order.
        for (self.pairs[0..self.count], 0..) |*pair, i| {
            if (pair.motion != null) self.report(pair, frames[2 * i].position, now, false);
        }
        return changed;
    }

    fn interrupt(self: *Layout, frames: []const t.Frame, id: t.WindowId, now: u64) void {
        if (id.part != .shell) return;
        const i = self.indexOf(id.scope) orelse return;
        const pair = &self.pairs[i];
        if (pair.motion != null) self.report(pair, frames[2 * i].position, now, true);
    }

    pub fn startDrag(self: *Layout, frames: []const t.Frame, id: t.WindowId, now: u64) void {
        self.dragging = null;
        if (!self.can_position) return;
        const i = self.indexOf(id.scope) orelse return;
        const frame = &frames[2 * i + @as(usize, @intFromBool(id.part == .balloon))];
        if (frame.locked or frame.bitmap == null) return;
        self.interrupt(frames, id, now);
        if (id.part == .shell) {
            for (self.pairs[0..self.count]) |*member| member.dragged_anchor = null;
            for (self.sticky.members(id.scope)) |scope| {
                const j = self.indexOf(scope) orelse continue;
                const motion = self.pairs[j].motion orelse continue;
                if (!motion.request.ignore_sticky) self.interrupt(frames, .{ .scope = scope }, now);
            }
        }
        const pair = &self.pairs[i];
        const from = if (id.part == .shell) pair.anchor orelse return else pair.drag;
        self.dragging = .{ .id = id, .from = from };
    }

    pub fn endDrag(self: *Layout, id: t.WindowId) !void {
        const drag = self.dragging orelse return;
        if (!std.meta.eql(drag.id, id)) return;
        self.dragging = null;
        const to = drag.to orelse return;
        if (std.meta.eql(drag.from, to)) return;
        const position: Position = switch (id.part) {
            .shell => .{ .scope = id.scope, .anchor = to },
            .balloon => .{ .scope = id.scope, .drag = to },
        };
        var memory = std.heap.ArenaAllocator.init(self.bridge.gpa);
        defer memory.deinit();
        try self.bridge.signal(memory.allocator(), .{ .kind = .personal, .personal = .{ .position = position } });
        if (id.part == .shell) for (self.pairs[0..self.count]) |*pair| {
            const anchor = pair.dragged_anchor orelse continue;
            try self.bridge.signal(memory.allocator(), .{ .kind = .personal, .personal = .{ .position = .{ .scope = pair.scope, .anchor = anchor } } });
        };
    }

    pub fn reposition(self: *Layout, frames: []t.Frame, id: t.WindowId, pos: Point, area: t.Area, now: u64) bool {
        const i = self.indexOf(id.scope) orelse return false;
        const pair = &self.pairs[i];
        const shell = &frames[2 * i];
        const balloon = &frames[2 * i + 1];
        const frame = if (id.part == .shell) shell else balloon;
        if (frame.locked or frame.bitmap == null or (id.part == .shell and !self.can_position)) return false;
        const side_info = if (id.part == .balloon) BalloonSide.from(balloon, pair.right != null and pair.right.? != balloon.right) else null;
        const size = if (side_info) |s| s.size else common.Size.from(frame.bitmap.?);
        const bounded = if (side_info) |s| self.can_position and s.limit else true;
        var dest = area;
        if (bounded and (dest.w <= 0 or dest.h <= 0)) {
            dest = pair.area;
            if (self.monitors) |lookup| dest = lookup.at(lookup.context, rectangle(pos, size)) orelse dest;
        }
        switch (id.part) {
            .shell => {
                self.interrupt(frames, id, now);
                const before = shell.position;
                pair.area = dest;
                pair.park(shell, shell.desktop_alignment, pos, .drag);
                pair.place(self, shell, balloon, true);
                if (self.dragging) |drag| {
                    if (std.meta.eql(drag.id, id)) self.follow(frames, id.scope, sub(shell.position, before), true);
                }
            },
            .balloon => {
                const point = if (bounded) fit(dest, size, pos) else pos;
                pair.balloon_destination = if (bounded and self.monitors != null and !std.meta.eql(dest, pair.area))
                    .{ .rect = rectangle(point, size), .work = dest }
                else
                    null;
                pair.drag = sub(point, pair.natural);
                balloon.position = point;
            },
        }
        // Native configure notifications also reposition windows. Only a
        // matching grab owns a preference, and later script frames cannot
        // replace the sample with a tweened anchor before button release.
        if (self.dragging) |*drag| {
            if (std.meta.eql(drag.id, id)) drag.to = if (id.part == .shell) pair.anchor else pair.drag;
        }
        return true;
    }
};

fn testBridge() relay.Bridge {
    return .{
        .io = testing.io,
        .gpa = testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&.{}),
    };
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

test "prompt screen coordinates affect only the editor and respect signed work areas" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .bridge = &bridge, .area = test_area, .primary = test_area };
    layout.sync(&frames, &.{}, false, false, 0);
    const original = frames[1].position;
    const anchor = frames[0].position;
    frames[1].editor_position = .{ .left = -713, .top = 700 };
    layout.sync(&frames, &.{}, false, false, 1);
    try testing.expectEqual(Point{ .x = -713, .y = 468 }, frames[1].position);
    try testing.expectEqual(anchor, frames[0].position);
    frames[1].editor_position = .{};
    layout.sync(&frames, &.{}, false, false, 2);
    try testing.expectEqual(original, frames[1].position);
}

test "windowposition.limit never replaces a dragged offset, a drag lock or a script anchor" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .area = test_area, .bridge = &bridge };
    frames[1].balloon_limit = false;
    layout.sync(&frames, &.{}, false, false, 0);
    try testing.expectEqual(Point{ .x = -227, .y = 473 }, frames[1].position);
    const dragged = Point{ .x = -819, .y = 550 };
    layout.startDrag(&frames, frames[1].id, 1);
    try testing.expect(layout.reposition(&frames, frames[1].id, dragged, test_area, 2));
    try testing.expectEqual(dragged, frames[1].position);
    try layout.endDrag(frames[1].id);

    frames[1].balloon_limit = true;
    layout.sync(&frames, &.{}, false, false, 3);
    try testing.expectEqual(Point{ .x = -800, .y = 468 }, frames[1].position);
    frames[1].balloon_limit = false;
    frames[1].locked = true;
    frames[0].locked = true;
    layout.sync(&frames, &.{.{ .serial = 1, .scope = 0, .base = .global, .x = -870, .y = 570 }}, false, false, 4);
    try testing.expectEqual(Point{ .x = -870, .y = 570 }, frames[0].position);
    try testing.expectEqual(Point{ .x = -887, .y = 575 }, frames[1].position);
    try testing.expect(!layout.reposition(&frames, frames[1].id, dragged, test_area, 5));
    frames[1].locked = false;
    layout.sync(&frames, &.{}, false, false, 6);
    try testing.expectEqual(Point{ .x = -1479, .y = 652 }, frames[1].position);
}

test "windowposition.limit follows the automatic side and its dimensions before and after repaint" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .area = test_area, .bridge = &bridge };
    const speech = &frames[1];
    speech.alternate = .{ .x = 17, .y = -275 };
    speech.alternate_size = .{ .x = 52, .y = 48 };
    speech.alternate_limit = false;
    layout.sync(&frames, &.{}, false, false, 0);
    try testing.expect(layout.reposition(&frames, frames[0].id, .{ .x = -700, .y = 12 }, test_area, 1));
    try testing.expectEqual(true, layout.side(0).?);
    try testing.expectEqual(Point{ .x = -680, .y = -258 }, speech.position);
    const beyond = Point{ .x = -2, .y = 490 };
    try testing.expect(layout.reposition(&frames, speech.id, beyond, test_area, 2));
    try testing.expectEqual(beyond, speech.position);

    speech.alternate_limit = true;
    speech.alternate.?.y = 0;
    speech.balloon_limit = false;
    layout.sync(&frames, &.{}, false, true, 3);
    try testing.expectEqual(true, layout.side(0).?);
    try testing.expect(layout.reposition(&frames, speech.id, beyond, test_area, 4));
    try testing.expectEqual(Point{ .x = -52, .y = 452 }, speech.position);
    speech.editor_position = .{ .left = -4, .top = 512 };
    layout.reflow(&frames);
    try testing.expectEqual(Point{ .x = -52, .y = 452 }, speech.position);

    // One-sided artwork shares the same limit in either direction.
    speech.alternate_limit = null;
    layout.reflow(&frames);
    try testing.expectEqual(Point{ .x = -4, .y = 512 }, speech.position);
    try testing.expectEqual(.output, speech.reference);
}

test "windowposition.limit follows a remote drag and partial editor coordinates through panel changes" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .bridge = &bridge };
    const Displays = struct {
        fn resolve(ctx: *anyopaque, rect: t.Area) ?t.Area {
            const remote: *const t.Area = @ptrCast(@alignCast(ctx));
            return if (rect.x >= 100) remote.* else test_area;
        }
    };
    var second = t.Area{ .x = 100, .y = -170, .w = 400, .h = 800 };
    const tick = t.Input{ .kind = .tick, .area = test_area, .monitors = .{ .context = &second, .at = Displays.resolve } };
    _ = layout.configure(tick);
    layout.sync(&frames, &.{}, false, false, 0);
    const anchor = frames[0].position;
    try testing.expect(layout.reposition(&frames, frames[1].id, .{ .x = 470, .y = 512 }, .{}, 1));
    second.w = 250;
    second.h = 640;
    try testing.expect(layout.configure(tick));
    layout.sync(&frames, &.{}, false, false, 2);
    try testing.expectEqual(Point{ .x = 330, .y = 438 }, frames[1].position);
    try testing.expect(!layout.configure(tick));

    frames[1].editor_position = .{ .left = 410 };
    layout.sync(&frames, &.{}, false, true, 3);
    try testing.expectEqual(Point{ .x = 330, .y = 438 }, frames[1].position);
    second.h = 800;
    try testing.expect(layout.configure(tick));
    layout.sync(&frames, &.{}, false, false, 4);
    // The unspecified Y comes from the anchor, not the Shell monitor's clamp.
    try testing.expectEqual(Point{ .x = 330, .y = 473 }, frames[1].position);
    frames[1].balloon_limit = false;
    layout.sync(&frames, &.{}, false, false, 5);
    try testing.expectEqual(Point{ .x = 410, .y = 473 }, frames[1].position);
    try testing.expectEqual(anchor, frames[0].position);
}

test "a late Shell docks its bitmap, not the Balloon or signed origin, through scaling and work area changes" {
    var frames = try testWindows(testing.allocator);
    const original = frames[0].bitmap.?;
    defer testing.allocator.free(original.pixels);
    const scaled = try @import("../surface/model.zig").Bitmap.init(testing.allocator, 40, 64);
    defer testing.allocator.free(scaled.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .bridge = &bridge };
    _ = layout.configure(.{ .kind = .tick, .area = test_area });
    frames[0].bitmap = null;
    frames[1].origin.y = -90;
    layout.sync(&frames, &.{}, false, false, 0);
    frames[0].bitmap = original;
    layout.sync(&frames, &.{}, false, false, 1);
    try testing.expectEqual(Point{ .x = -210, .y = 468 }, frames[0].position);
    try testing.expectEqual(383, frames[1].position.y);
    const other = frames[2].position;

    frames[0].bitmap = scaled;
    frames[0].origin = .{ .x = -6, .y = -10 };
    layout.sync(&frames, &.{}, false, false, 2);
    try testing.expectEqual(Point{ .x = -213, .y = 436 }, frames[0].position);
    try testing.expectEqual(356, frames[1].position.y);
    try testing.expectEqual(other, frames[2].position);

    // An oversized Shell still ends at the panel, rather than covering it.
    const small = t.Area{ .x = -180, .y = -80, .w = 120, .h = 48 };
    try testing.expect(layout.configure(.{ .kind = .tick, .area = small }));
    layout.sync(&frames, &.{}, false, false, 3);
    try testing.expectEqual(Point{ .x = -180, .y = -96 }, frames[0].position);
    try testing.expectEqual(-64, frames[2].position.y);
    try testing.expect(!layout.configure(.{ .kind = .tick, .area = small }));

    // Neither a virtual desktop origin nor a too-large bitmap should wrap.
    const limit = t.Area{ .x = std.math.minInt(i32), .y = std.math.minInt(i32), .w = 16, .h = 48 };
    _ = layout.configure(.{ .kind = .tick, .area = limit });
    layout.sync(&frames, &.{}, false, false, 4);
    try testing.expectEqual(Point{ .x = limit.x, .y = limit.y }, frames[0].position);
}

test "docking preserves a right-edge anchor through a wider pose and a scripted horizontal exit" {
    var frames = try testWindows(testing.allocator);
    const initial = frames[0].bitmap.?;
    defer testing.allocator.free(initial.pixels);
    const wide = try @import("../surface/model.zig").Bitmap.init(testing.allocator, 80, 64);
    defer testing.allocator.free(wide.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .bridge = &bridge, .area = test_area, .primary = test_area };
    layout.sync(&frames, &.{}, false, false, 0);
    try testing.expect(layout.reposition(&frames, frames[0].id, .{ .x = -20, .y = 468 }, test_area, 1));
    frames[0].bitmap = wide;
    layout.sync(&frames, &.{}, false, false, 2);
    try testing.expectEqual(Point{ .x = -20, .y = 436 }, frames[0].position);
    frames[0].bitmap = initial;
    layout.sync(&frames, &.{}, false, false, 3);
    try testing.expectEqual(Point{ .x = -20, .y = 468 }, frames[0].position);
    layout.sync(&frames, &.{.{ .scope = 0, .serial = 1, .base = .global, .x = 42 }}, false, false, 4);
    frames[0].bitmap = wide;
    layout.sync(&frames, &.{}, false, false, 5);
    try testing.expectEqual(Point{ .x = 42, .y = 436 }, frames[0].position);
    layout.sync(&frames, &.{.{ .scope = 0, .serial = 2, .base = .global, .y = 0 }}, false, false, 6);
    try testing.expectEqual(Point{ .x = 42 }, frames[0].position);
    try testing.expectEqual(.output, frames[0].reference);
    try testing.expectEqual(.output, frames[1].reference);
}

test "automatic docking attracts a drag near the panel but preserves a saved gap and a deliberate free drag" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    bridge.config.personal.positions = &.{
        .{ .scope = 0, .anchor = .{ .x = -197, .y = 465 } },
        .{ .scope = 12, .anchor = .{ .x = -550, .y = 468 } },
    };
    var layout = Layout{ .bridge = &bridge, .area = test_area, .primary = test_area };
    layout.sync(&frames, &.{}, false, false, 0);
    try testing.expectEqual(Point{ .x = -200, .y = 460 }, frames[0].position);
    const id = frames[0].id;
    layout.startDrag(&frames, id, 1);
    try testing.expect(layout.reposition(&frames, id, .{ .x = -250, .y = 452 }, test_area, 2));
    try testing.expectEqual(Point{ .x = -250, .y = 468 }, frames[0].position);
    try layout.endDrag(id);
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const saved = (try relay.decode(relay.Notice, a, try bridge.poll(a))).personal.?.position;
    try testing.expectEqual(Position{ .scope = 0, .anchor = .{ .x = -247, .y = 473 } }, saved);

    layout.startDrag(&frames, id, 3);
    try testing.expect(layout.reposition(&frames, id, .{ .x = -300, .y = 451 }, test_area, 4));
    frames[0].locked = true;
    layout.sync(&frames, &.{}, false, false, 5);
    try testing.expect(!layout.reposition(&frames, id, .{ .y = 460 }, test_area, 6));
    try layout.endDrag(id);
    try testing.expectEqualStrings("", try bridge.poll(a));
    var shorter = test_area;
    shorter.h -= 10;
    _ = layout.configure(.{ .kind = .tick, .area = shorter });
    layout.sync(&frames, &.{}, false, false, 7);
    try testing.expectEqual(Point{ .x = -300, .y = 451 }, frames[0].position);
    try testing.expectEqual(Point{ .x = -550, .y = 458 }, frames[2].position);
}

test "explicit edges constrain drags but not script motion or independent free placement" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .bridge = &bridge, .area = test_area, .primary = test_area };
    frames[0].desktop_alignment = .top;
    frames[2].desktop_alignment = .free;
    layout.sync(&frames, &.{}, false, false, 0);
    try testing.expectEqual(-100, frames[0].position.y);
    try testing.expectEqual(184, frames[2].position.y);
    const near = Point{ .x = -480, .y = 465 };
    try testing.expect(layout.reposition(&frames, frames[2].id, near, test_area, 1));
    try testing.expectEqual(near, frames[2].position);
    try testing.expect(layout.reposition(&frames, frames[0].id, .{ .x = -260, .y = 50 }, test_area, 2));
    try testing.expectEqual(Point{ .x = -260, .y = -100 }, frames[0].position);
    frames[0].desktop_alignment = .bottom;
    layout.sync(&frames, &.{}, false, false, 3);
    try testing.expectEqual(468, frames[0].position.y);
    const moves = [_]move.Request{.{ .scope = 0, .serial = 1, .base = .me, .y = -12, .duration = 100 }};
    layout.sync(&frames, &moves, false, false, 4);
    layout.sync(&frames, &moves, false, false, 54);
    try testing.expectEqual(462, frames[0].position.y);
    try testing.expect(layout.advance(&frames, 104));
    layout.sync(&frames, &.{}, false, false, 105);
    layout.reflow(&frames);
    try testing.expectEqual(456, frames[0].position.y);
    try testing.expectEqual(near, frames[2].position);
    try testing.expect(layout.reposition(&frames, frames[0].id, .{ .x = -270, .y = 80 }, test_area, 106));
    try testing.expectEqual(Point{ .x = -270, .y = 468 }, frames[0].position);
}

test "side docks constrain native drags and follow each work area without moving the other pair" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .bridge = &bridge, .area = test_area, .primary = test_area };
    frames[0].desktop_alignment = .right;
    frames[2].desktop_alignment = .left;
    layout.sync(&frames, &.{}, false, false, 0);
    try testing.expectEqual(Point{ .x = -20, .y = 184 }, frames[0].position);
    try testing.expectEqual(Point{ .x = -800, .y = 184 }, frames[2].position);
    layout.startDrag(&frames, frames[0].id, 1);
    try testing.expect(layout.reposition(&frames, frames[0].id, .{ .x = -400, .y = 77 }, test_area, 2));
    try layout.endDrag(frames[0].id);
    try testing.expectEqual(Point{ .x = -20, .y = 77 }, frames[0].position);
    try testing.expectEqual(Point{ .x = -37, .y = 82 }, frames[1].position);
    const second = t.Area{ .x = 10, .y = -20, .w = 400, .h = 200 };
    try testing.expect(layout.reposition(&frames, frames[2].id, .{ .x = 270, .y = 42 }, second, 3));
    try testing.expectEqual(Point{ .x = 10, .y = 42 }, frames[2].position);
    try testing.expectEqual(Point{ .x = 30, .y = 42 }, frames[3].position);
    const resized = t.Area{ .x = -800, .y = -100, .w = 750, .h = 600 };
    _ = layout.configure(.{ .kind = .tick, .area = resized });
    layout.sync(&frames, &.{}, false, false, 4);
    try testing.expectEqual(Point{ .x = -70, .y = 77 }, frames[0].position);
    frames[0].desktop_alignment = .free;
    layout.sync(&frames, &.{}, false, false, 5);
    const free = Point{ .x = -333, .y = 467 };
    try testing.expect(layout.reposition(&frames, frames[0].id, free, resized, 6));
    try testing.expectEqual(free, frames[0].position);
}

test "a docked companion tracks its own panel even when the active and primary areas are unchanged" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .bridge = &bridge };
    const Displays = struct {
        fn resolve(ctx: *anyopaque, rect: t.Area) ?t.Area {
            const second: *const t.Area = @ptrCast(@alignCast(ctx));
            return if (rect.x >= 0) second.* else test_area;
        }
    };
    var second = t.Area{ .y = -200, .w = 640, .h = 480 };
    const tick = t.Input{ .kind = .tick, .area = test_area, .monitors = .{ .context = &second, .at = Displays.resolve } };
    _ = layout.configure(tick);
    layout.sync(&frames, &.{}, false, false, 0);
    const primary = frames[0].position;
    // A native move need not supply an area when a rectangle lookup exists.
    try testing.expect(layout.reposition(&frames, frames[2].id, .{ .x = 100, .y = 244 }, .{}, 1));
    try testing.expectEqual(Point{ .x = 100, .y = 248 }, frames[2].position);
    second.h -= 30;
    try testing.expect(layout.configure(tick));
    layout.sync(&frames, &.{}, false, false, 2);
    try testing.expectEqual(Point{ .x = 100, .y = 218 }, frames[2].position);
    try testing.expectEqual(primary, frames[0].position);
    try testing.expect(!layout.configure(tick));
    layout.sync(&frames, &.{}, true, false, 3);
    try testing.expectEqual(Point{ .x = -610, .y = 468 }, frames[2].position);
}

test "a locked Shell cannot interrupt a tween and a later script cannot replace a drag sample" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .bridge = &bridge, .area = test_area };
    const id = frames[0].id;
    frames[0].locked = true;
    layout.sync(&frames, &.{.{ .scope = 0, .serial = 1, .base = .me, .y = -100, .duration = 100 }}, false, false, 0);
    layout.startDrag(&frames, id, 10);
    try testing.expect(layout.advance(&frames, 50));
    try testing.expectEqual(418, frames[0].position.y);
    frames[0].locked = false;
    layout.startDrag(&frames, id, 51);
    try testing.expect(!layout.advance(&frames, 60));
    try testing.expect(layout.reposition(&frames, id, .{ .x = -330, .y = 465 }, test_area, 61));
    layout.sync(&frames, &.{.{ .scope = 0, .serial = 2, .base = .me, .y = -80 }}, false, false, 62);
    try testing.expectEqual(388, frames[0].position.y);
    try layout.endDrag(id);
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const saved = (try relay.decode(relay.Notice, a, try bridge.poll(a))).personal.?.position;
    try testing.expectEqual(Position{ .scope = 0, .anchor = .{ .x = -327, .y = 473 } }, saved);
}

test "drag end remembers only the moved part of a sparse scope and restores it on restart" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var layout = Layout{ .area = test_area, .primary = test_area, .bridge = &bridge };
    layout.sync(&frames, &.{}, false, false, 0);
    const other = frames[0].position;
    const body = frames[2].id;
    const bubble = frames[3].id;
    layout.startDrag(&frames, body, 1);
    try testing.expect(layout.reposition(&frames, body, .{ .x = -430 }, test_area, 2));
    try testing.expect(layout.reposition(&frames, body, .{ .x = -410, .y = 90 }, test_area, 3));
    try testing.expectEqualStrings("", try bridge.poll(a));
    try layout.endDrag(body);
    try layout.endDrag(body);
    const shell = (try relay.decode(relay.Notice, a, try bridge.poll(a))).personal.?.position;
    try testing.expectEqual(Position{ .scope = 12, .anchor = .{ .x = -410, .y = 90 } }, shell);

    // A script moves the character before the user adjusts its speech.
    layout.sync(&frames, &.{.{ .scope = 12, .serial = 1, .base = .me, .x = 80 }}, false, false, 4);
    layout.startDrag(&frames, bubble, 5);
    try testing.expect(layout.reposition(&frames, bubble, .{ .x = -300, .y = 83 }, test_area, 6));
    try layout.endDrag(bubble);
    const balloon = (try relay.decode(relay.Notice, a, try bridge.poll(a))).personal.?.position;
    try testing.expectEqual(Position{ .scope = 12, .drag = .{ .x = 10, .y = -7 } }, balloon);

    bridge.config.personal.positions = &.{.{ .scope = 12, .anchor = shell.anchor, .drag = balloon.drag }};
    var restarted = Layout{ .area = test_area, .primary = test_area, .bridge = &bridge };
    restarted.sync(&frames, &.{}, false, false, 7);
    try testing.expectEqual(other, frames[0].position);
    try testing.expectEqual(Point{ .x = -410, .y = 90 }, frames[2].position);
    try testing.expectEqual(Point{ .x = -380, .y = 83 }, frames[3].position);
    restarted.sync(&frames, &.{.{ .scope = 12, .serial = 2, .base = .me, .x = 30 }}, false, false, 8);
    restarted.sync(&frames, &.{}, false, false, 9);
    try testing.expectEqual(Point{ .x = -350, .y = 83 }, frames[3].position);
    try testing.expectEqualStrings("", try bridge.poll(a));
}

test "restart fits the signed Shell origin to the saved monitor or the remaining work area" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    bridge.config.personal.positions = &.{.{ .scope = 0, .anchor = .{ .x = 303, .y = 65 } }};
    const Displays = struct {
        fn resolve(ctx: *anyopaque, rect: t.Area) ?t.Area {
            const second: *const t.Area = @ptrCast(@alignCast(ctx));
            return if (rect.x >= second.x) second.* else null;
        }
    };
    var second = t.Area{ .x = 0, .w = 600, .h = 400 };
    var layout = Layout{ .area = test_area, .bridge = &bridge, .monitors = .{ .context = &second, .at = Displays.resolve } };
    layout.sync(&frames, &.{}, false, false, 0);
    try testing.expectEqual(Point{ .x = 300, .y = 60 }, frames[0].position);
    second.x = 500;
    var moved = Layout{ .area = test_area, .bridge = &bridge, .monitors = layout.monitors };
    moved.sync(&frames, &.{}, false, false, 0);
    try testing.expectEqual(Point{ .x = -20, .y = 60 }, frames[0].position);
}

test "locked or unpositionable windows and resets cannot revive or overwrite startup positions" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    bridge.config.personal.positions = &.{
        .{ .scope = 0, .anchor = .{ .x = -397, .y = 65 }, .drag = .{ .x = 40 } },
        .{ .scope = 12, .anchor = .{ .x = -200 }, .drag = .{ .x = 70 } },
    };
    var compositor = Layout{ .area = test_area, .bridge = &bridge, .can_position = false };
    compositor.sync(&frames, &.{}, false, false, 0);
    const default_shell = frames[0].position;
    try testing.expectEqual(Point{ .x = -210, .y = 184 }, default_shell);
    try testing.expectEqual(-227, frames[1].position.x);

    var layout = Layout{ .area = test_area, .primary = test_area, .bridge = &bridge };
    frames[1].locked = true;
    layout.sync(frames[0..2], &.{}, false, false, 1);
    try testing.expectEqual(-417, frames[1].position.x);
    layout.sync(frames[0..2], &.{}, false, true, 2);
    frames[1].locked = false;
    layout.sync(frames[0..2], &.{}, false, false, 3);
    try testing.expectEqual(-417, frames[1].position.x);

    // Native configure notifications are not gestures. A reset also
    // supersedes a drag still awaiting its release, including for late scopes.
    try testing.expect(layout.reposition(&frames, frames[0].id, .{ .x = -500 }, test_area, 4));
    try layout.endDrag(frames[0].id);
    layout.startDrag(&frames, frames[0].id, 5);
    try testing.expect(layout.reposition(&frames, frames[0].id, .{ .x = -450 }, test_area, 6));
    layout.sync(frames[0..2], &.{}, true, true, 7);
    try layout.endDrag(frames[0].id);
    layout.sync(&frames, &.{}, false, false, 8);
    try testing.expectEqual(Point{ .x = -590, .y = 468 }, frames[3].position);
    try testing.expectEqual(Point{ .x = -410, .y = 468 }, frames[0].position);
    try testing.expectEqualStrings("", try bridge.poll(testing.allocator));
}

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
    const step = Point{ .x = -45, .y = -42 };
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
    try testing.expectEqual(body.y + step.y + 5 + 9, frames[1].position.y);
    try testing.expectEqual(body.x + step.x - 4, frames[0].position.x);
}

test "Balloon automatic side compares both bodies before fitting a protruding online frame" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .area = test_area, .primary = test_area, .bridge = &bridge };
    const speech = &frames[1];
    speech.alternate = .{ .x = 17 };
    speech.balloon_body = .{ .w = 20, .h = 24 };
    layout.sync(&frames, &.{}, false, false, 0);
    const near_bottom = Point{ .x = -200, .y = 468 };
    try testing.expect(layout.reposition(&frames, frames[0].id, near_bottom, test_area, 1));
    try testing.expectEqual(false, layout.side(0).?);
    try testing.expectEqual(468, speech.position.y);
    layout.sync(&frames, &.{}, false, false, 2);
    try testing.expectEqual(false, layout.side(0).?);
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

test "sticky drags move both balloons and save only the grabbed group, with a constrained axis" {
    const first = try testWindows(testing.allocator);
    defer testing.allocator.free(first[0].bitmap.?.pixels);
    var frames = first ++ first;
    for (frames[4..]) |*frame| frame.id.scope += 30;
    frames[2].desktop_alignment = .top;
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .area = test_area, .bridge = &bridge };
    layout.sticky = @import("../desktop/window_groups.zig").Groups.descriptor("seriko.sticky-window,12,0\nseriko.sticky-window,30,42").sticky;
    layout.sync(&frames, &.{}, false, false, 0);
    const before = frames;
    const id = frames[0].id;
    layout.startDrag(&frames, id, 1);
    const step = Point{ .x = -22, .y = -80 };
    try testing.expect(layout.reposition(&frames, id, add(before[0].position, step), test_area, 2));
    try layout.endDrag(id);
    try testing.expectEqual(add(before[0].position, step), frames[0].position);
    // The primary Balloon's natural Y starts five pixels below the panel.
    try testing.expectEqual(Point{ .x = before[1].position.x - 22, .y = 393 }, frames[1].position);
    try testing.expectEqual(add(before[2].position, .{ .x = -22 }), frames[2].position);
    try testing.expectEqual(add(before[3].position, .{ .x = -22 }), frames[3].position);
    for (frames[4..], before[4..]) |actual, original| try testing.expectEqual(original.position, actual.position);
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var notices = std.mem.tokenizeScalar(u8, try bridge.poll(a), '\n');
    const leader = (try relay.decode(relay.Notice, a, notices.next().?)).personal.?.position;
    const follower = (try relay.decode(relay.Notice, a, notices.next().?)).personal.?.position;
    try testing.expectEqual(Position{ .scope = 0, .anchor = sub(frames[0].position, frames[0].origin) }, leader);
    try testing.expectEqual(Position{ .scope = 12, .anchor = frames[2].position }, follower);
    try testing.expect(notices.next() == null);
    layout.sync(&frames, &.{}, true, false, 3);
    for (frames, before) |actual, original| try testing.expectEqual(original.position, actual.position);
}

test "sticky tweens follow cumulative displacement, standalone options and drag cancellation" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .area = test_area, .bridge = &bridge };
    layout.sticky = @import("../desktop/window_groups.zig").Groups.descriptor("seriko.sticky-window,0,12").sticky;
    layout.sync(&frames, &.{}, false, false, 0);
    const before = frames;
    var moves: move.Moves = .{};
    defer moves.discard(testing.allocator);
    _ = try moves.submit(testing.allocator, .{ .kind = .move, .scope = 12, .args = &.{ "moveasync", "--base=me", "--X=60", "--Y=-50", "--time=100" } }, 1, &.{});
    const tween = [_]move.Request{moves.entries[0].request};
    layout.sync(&frames, &tween, false, false, 10);
    try testing.expect(layout.advance(&frames, 30));
    layout.sync(&frames, &tween, false, false, 60);
    for (frames, before, 0..) |actual, original, i| {
        const initial_y = if (i == 1) 473 else original.position.y;
        try testing.expectEqual(Point{ .x = original.position.x + 30, .y = initial_y - 25 }, actual.position);
    }
    layout.startDrag(&frames, frames[0].id, 70);
    try testing.expect(!layout.advance(&frames, 110));
    try testing.expect(layout.completed[0].canceled and layout.completed[0].scope == 12);
    try layout.endDrag(frames[0].id);
    _ = try moves.submit(testing.allocator, .{ .kind = .move, .scope = 0, .args = &.{ "move", "--base=me", "--X=21", "--option=ignore-sticky-window", "--option=unknown" } }, 1, &.{});
    const solo = [_]move.Request{moves.entries[0].request};
    layout.sync(&frames, &solo, false, false, 111);
    try testing.expectEqual(before[0].position.x + 51, frames[0].position.x);
    try testing.expectEqual(before[2].position.x + 30, frames[2].position.x);
}

test "sticky movement follows the tween, not a taller docked pose or a changed signed origin" {
    var frames = try testWindows(testing.allocator);
    const initial = frames[0].bitmap.?;
    defer testing.allocator.free(initial.pixels);
    const taller = try @import("../surface/model.zig").Bitmap.init(testing.allocator, 20, 52);
    defer testing.allocator.free(taller.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .area = test_area, .bridge = &bridge };
    layout.sticky = @import("../desktop/window_groups.zig").Groups.descriptor("seriko.sticky-window,0,12").sticky;
    const walk = [_]move.Request{.{ .scope = 0, .serial = 1, .base = .me, .duration = 100, .x = 80 }};
    layout.sync(&frames, &walk, false, false, 0);
    try testing.expect(layout.advance(&frames, 25));
    frames[0].bitmap = taller;
    // Reflow places the leader at the next tween X already, but that is
    // still 20 px of real travel for its follower. Height is not travel.
    frames[0].origin.x += 20;
    layout.sync(&frames, &walk, false, false, 50);
    try testing.expectEqual(Point{ .x = -170, .y = 448 }, frames[0].position);
    try testing.expectEqual(Point{ .x = -570, .y = 468 }, frames[2].position);
    try testing.expect(layout.advance(&frames, 100));
    try testing.expectEqual(Point{ .x = -130, .y = 448 }, frames[0].position);
    try testing.expectEqual(Point{ .x = -530, .y = 468 }, frames[2].position);
    try testing.expectEqual(Point{}, layout.completed[0].remaining);
}

test "simultaneous sticky and solo destinations remain exact through the final frame" {
    var frames = try testWindows(testing.allocator);
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var bridge = testBridge();
    defer bridge.deinit();
    var layout = Layout{ .area = test_area, .bridge = &bridge };
    layout.sticky = @import("../desktop/window_groups.zig").Groups.descriptor("seriko.sticky-window,0,12").sticky;
    const requests = [_]move.Request{
        .{ .scope = 0, .serial = 1, .base = .me, .x = 20, .ignore_sticky = true },
        .{ .scope = 12, .serial = 2, .base = .me, .x = 40 },
    };
    layout.sync(&frames, &requests, false, false, 0);
    try testing.expectEqual(-190, frames[0].position.x);
    try testing.expectEqual(-570, frames[2].position.x);
    try testing.expectEqual(frames[0].position, layout.completed[0].position.?);
    try testing.expectEqual(frames[2].position, layout.completed[1].position.?);
    layout.completed_count = 0;
    const competing = [_]move.Request{
        .{ .scope = 0, .serial = 4, .base = .me, .x = -20 },
        .{ .scope = 12, .serial = 3, .base = .me, .x = 100 },
    };
    layout.sync(&frames, &competing, false, false, 1);
    try testing.expectEqual(-210, frames[0].position.x);
    try testing.expectEqual(-590, frames[2].position.x);
    try testing.expect(layout.completed[0].serial == 3 and layout.completed[0].canceled);
    try testing.expect(layout.completed[1].serial == 4 and !layout.completed[1].canceled);
}

test "a timed move survives fresh frames, carries an adjusted balloon, and acknowledges only once" {
    var buffer: [1]relay.Job = undefined;
    var bridge = testBridge();
    bridge.jobs = .initBuffer(&buffer);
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
    const shift = Point{ .x = -10, .y = -24 };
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
    const step = Point{ .x = -27, .y = -38 };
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
